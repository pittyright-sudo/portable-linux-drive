<#
.SYNOPSIS
  Highly automated, one-click builder that installs any Linux ISO onto an external SSD/USB drive
  as a plug-and-play, UEFI-bootable portable Linux system — without touching your internal drive.
  Features:
    - Lets you explicitly choose your removable/external drive and Linux ISO file
    - Wrong-drive guardrails (shows model, serial, labels; warns on non-USB or Windows folders)
    - Automatic SHA256 ISO checksum verification when a .sha256 / SHA256SUMS file is present
    - Saves a session log (%TEMP%\PortableLinuxBuilder\run.log) for easy troubleshooting
    - Auto-elevates via UAC, saves RunOnce resume state across Hypervisor Platform reboot
    - Auto-installs VirtualBox via winget if missing
    - Phase 2: 100% automatic headless Alpine rescue VM runs portable-fix.sh -y (zero terminal/pasting!)
    - Safe VM cleanup with lock-release retries + optional boot-verification VM in -TestMode
#>

param(
  [switch]$TestMode,
  [int]$TestDiskSizeGB = 32,
  [switch]$FixOnly,
  [switch]$SkipDrivers,
  [int]$DiskNumber = -1,
  [string]$IsoFile = '',
  [switch]$AutoConfirm,
  [switch]$NoPause
)

$AppVersion = '2.0.4'
$ErrorActionPreference = 'Stop'
$ScriptDir  = Split-Path -Parent $MyInvocation.MyCommand.Path
$Launcher   = Join-Path $ScriptDir 'Make-Portable-Linux.bat'
$WorkDir    = Join-Path $env:TEMP 'PortableLinuxBuilder'
$LogFile    = Join-Path $WorkDir 'run.log'
$TestVdi    = Join-Path $WorkDir 'test-ssd.vdi'
$FlashVdi   = Join-Path $WorkDir 'flash-stage.vdi'
$ResumeFile = Join-Path $WorkDir 'resume.json'
$FixSrcDir   = Join-Path $WorkDir 'fixiso'
$FixIso      = Join-Path $WorkDir 'portfix.iso'
$AlpineIso   = Join-Path $WorkDir 'alpine-standard.iso'
$SerialLog   = Join-Path $WorkDir 'portfix-serial.log'
$FixScript   = Join-Path $ScriptDir 'portable-fix.sh'
$RunOnceKey  = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce'
$RunOnceVal  = 'PortableLinuxBuilderResume'
$VmName      = 'PortableLinux-Builder'
$FixVmName   = 'PortableLinux-Portfix'
$VerifyName  = 'PortableLinux-Verify'
$VmDir       = Join-Path $env:USERPROFILE "VirtualBox VMs\$VmName"
$FixVmDir    = Join-Path $env:USERPROFILE "VirtualBox VMs\$FixVmName"
$VerifyDir   = Join-Path $env:USERPROFILE "VirtualBox VMs\$VerifyName"
$VbmPath     = 'C:\Program Files\Oracle\VirtualBox\VBoxManage.exe'

# ---------------- UI Helpers ----------------
function Write-Banner {
  if (-not $NoPause) { Clear-Host }
  Write-Host '================================================================' -ForegroundColor Cyan
  Write-Host "         PORTABLE LINUX SSD BUILDER  v$AppVersion (Auto Mode)          " -ForegroundColor Cyan
  Write-Host '================================================================' -ForegroundColor Cyan
  if ($TestMode) {
    Write-Host "  [TEST MODE] Using a virtual ${TestDiskSizeGB} GB .vdi file. NO real drives touched!" -ForegroundColor Yellow
    Write-Host '================================================================' -ForegroundColor Cyan
  }
  if ($FixOnly) {
    Write-Host '  [FIX-ONLY MODE] Re-running headless Phase 2 portability fix only.' -ForegroundColor Yellow
    Write-Host '================================================================' -ForegroundColor Cyan
  }
  Write-Host ''
  Write-Host '  What is going to happen:' -ForegroundColor White
  Write-Host '   1. Pick your removable USB/SSD drive and Linux ISO file.' -ForegroundColor Gray
  Write-Host '   2. Confirm ONCE to erase that USB drive. Your PC drive is safe.' -ForegroundColor Gray
  Write-Host '   3. This tool installs VirtualBox (if needed) and sets up a' -ForegroundColor Gray
  Write-Host '      temporary virtual PC. If Windows needs a reboot, it will' -ForegroundColor Gray
  Write-Host '      auto-resume right after login.' -ForegroundColor Gray
  Write-Host '   4. A Linux window opens: click through the normal installer,' -ForegroundColor Gray
  Write-Host '      then simply shut down the VM when finished.' -ForegroundColor Gray
  Write-Host '   5. AUTOMATIC (headless, no terminal): this tool applies the' -ForegroundColor Gray
  Write-Host '      portability fix so the drive boots on ANY PC.' -ForegroundColor Gray
  Write-Host '   6. Cleanup runs automatically and your drive is ready!' -ForegroundColor Gray
  Write-Host '      To use it later: plug in, tap F11/F12 at startup, pick it.' -ForegroundColor Gray
  Write-Host ''
  Write-Host '================================================================' -ForegroundColor Cyan
}

function Write-Step([int]$num, [int]$total, [string]$msg) {
  Write-Host "`n[$num/$total] $msg" -ForegroundColor Yellow
  Write-Host ('-' * 64) -ForegroundColor DarkGray
}

function Write-Ok([string]$msg)   { Write-Host "  [OK] $msg" -ForegroundColor Green }
function Write-Info([string]$msg) { Write-Host "  [..] $msg" -ForegroundColor Gray }
function Write-Warn([string]$msg) { Write-Host "  [!]  $msg" -ForegroundColor Magenta }

function Test-DiskHasWindows([int]$diskNumber) {
  $letters = @(Get-Partition -DiskNumber $diskNumber -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter } | Select-Object -ExpandProperty DriveLetter)
  foreach ($dl in $letters) {
    if (Test-Path "${dl}:\Windows\System32") { return $true }
  }
  return $false
}

function Test-IsoChecksum([string]$isoPath) {
  $dir  = Split-Path -Parent $isoPath
  $leaf = Split-Path -Leaf $isoPath
  $candidates = @(
    "$isoPath.sha256",
    "$isoPath.sha256sum",
    (Join-Path $dir 'SHA256SUMS'),
    (Join-Path $dir 'sha256sums.txt')
  )
  $sumFile = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
  if (-not $sumFile) {
    Write-Info 'No .sha256 / SHA256SUMS file found next to ISO (skipping checksum check).'
    return $true
  }

  $expected = $null
  foreach ($line in (Get-Content $sumFile -ErrorAction SilentlyContinue)) {
    if ($line -match '^([0-9a-fA-F]{64})\s+[\*\s]*(.+)$') {
      $hash = $Matches[1].ToLower()
      $name = Split-Path -Leaf ($Matches[2].Trim())
      if ($name -eq $leaf -or (Split-Path -Leaf $sumFile) -like "$leaf*") {
        $expected = $hash
        break
      }
    } elseif ($line -match '^\s*([0-9a-fA-F]{64})\s*$') {
      $expected = $Matches[1].ToLower()
      break
    }
  }
  if (-not $expected) {
    Write-Info "Found $(Split-Path -Leaf $sumFile), but no matching entry for $leaf (skipping)."
    return $true
  }

  Write-Info "Verifying SHA256 checksum using $(Split-Path -Leaf $sumFile)..."
  $actual = (Get-FileHash -Path $isoPath -Algorithm SHA256).Hash.ToLower()
  if ($actual -eq $expected) {
    Write-Ok "SHA256 verified! ($($actual.Substring(0,12))...)"
    return $true
  }

  Write-Warn 'SHA256 MISMATCH! The ISO may be corrupted or incomplete.'
  Write-Host "       Expected: $expected" -ForegroundColor Gray
  Write-Host "       Actual  : $actual" -ForegroundColor Gray
  $ans = (Read-Host '  Continue anyway? [y/N]').Trim()
  return ($ans -match '^(y|yes)$')
}

function Remove-VmSafely([string]$name, [string]$dir, [switch]$DetachPort0) {
  $oldPref = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $exists = (& $VbmPath list vms) -match "`"$name`""
    if (-not $exists) { return $true }

    if ($DetachPort0) {
      $detached = $false
      for ($i = 0; $i -lt 15; $i++) {
        & $VbmPath storageattach $name --storagectl SATA --port 0 --device 0 --medium none 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { $detached = $true; break }
        Start-Sleep -Seconds 1
      }
      if (-not $detached) {
        Write-Warn "Could not detach disk from '$name' automatically (VM may still be locked)."
      }
    }

    $unregOk = $false
    for ($i = 0; $i -lt 15; $i++) {
      & $VbmPath unregistervm $name --delete 2>$null | Out-Null
      if ($LASTEXITCODE -eq 0) { $unregOk = $true; break }
      Start-Sleep -Seconds 1
    }
    if ($unregOk) {
      if (Test-Path $dir) { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue }
      Write-Ok "Removed temporary VM '$name'."
    } else {
      Write-Warn "VirtualBox still holds a lock on '$name'. Close VirtualBox and remove it manually."
    }
    return $unregOk
  } finally {
    $ErrorActionPreference = $oldPref
  }
}

function Clear-ResumeState {
  Remove-Item $ResumeFile -Force -ErrorAction SilentlyContinue
  Remove-ItemProperty -Path $RunOnceKey -Name $RunOnceVal -ErrorAction SilentlyContinue
}

function Save-ResumeState($disk, [string]$isoPath) {
  New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
  $state = [ordered]@{
    FriendlyName = $disk.FriendlyName
    SerialNumber = $disk.SerialNumber
    Size         = [int64]$disk.Size
    IsoPath      = $isoPath
    Confirmed    = $true
  }
  $state | ConvertTo-Json | Set-Content -Path $ResumeFile -Encoding UTF8
  Set-ItemProperty -Path $RunOnceKey -Name $RunOnceVal -Value "`"$Launcher`""
}

function Get-AlpineVirtIso([string]$destPath) {
  if ((Test-Path $destPath) -and ((Get-Item $destPath).Length -gt 100MB)) {
    Write-Ok "Using cached Alpine rescue ISO ($destPath)."
    return $true
  }
  $baseUrl = 'https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/x86_64'
  Write-Info 'Fetching latest Alpine Linux rescue ISO metadata...'
  try {
    $yaml = Invoke-RestMethod -Uri "$baseUrl/latest-releases.yaml" -TimeoutSec 20
    $file = $null
    $sha  = $null
    $inStd = $false
    foreach ($line in ($yaml -split "`n")) {
      if ($line -match '^\s*-\s*$') { $inStd = $false }
      if ($line -match '^\s*flavor:\s*alpine-standard\s*$') { $inStd = $true }
      if ($inStd -and $line -match '^\s*file:\s*(alpine-standard-[^\s]+\.iso)\s*$') { $file = $Matches[1] }
      if ($inStd -and $line -match '^\s*sha256:\s*([0-9a-fA-F]{64})\s*$') { $sha = $Matches[1].ToLower() }
      if ($inStd -and $file -and $sha) { break }
    }
    if (-not $file) { throw 'Could not find alpine-standard ISO entry in latest-releases.yaml.' }

    $tmp = "$destPath.part"
    Write-Info "Downloading $file (~380 MB, cached for future runs)..."
    $ProgressPreference = 'SilentlyContinue'
    Invoke-WebRequest -Uri "$baseUrl/$file" -OutFile $tmp -TimeoutSec 300
    $ProgressPreference = 'Continue'

    if ($sha) {
      $actual = (Get-FileHash -Path $tmp -Algorithm SHA256).Hash.ToLower()
      if ($actual -ne $sha) {
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
        throw "Alpine ISO SHA256 mismatch! Expected $sha, got $actual."
      }
    }
    Move-Item -Path $tmp -Destination $destPath -Force
    Write-Ok "Downloaded and verified $file."
    return $true
  } catch {
    Write-Warn "Could not download Alpine rescue ISO: $($_.Exception.Message)"
    return $false
  }
}

function Build-PortfixIso([string]$sourceScript, [string]$outIso) {
  if (Test-Path $FixSrcDir) { Remove-Item $FixSrcDir -Recurse -Force }
  New-Item -ItemType Directory -Path $FixSrcDir -Force | Out-Null

  # Normalize portable-fix.sh to LF line endings
  $fixContent = [IO.File]::ReadAllText($sourceScript) -replace "`r`n", "`n"
  [IO.File]::WriteAllText((Join-Path $FixSrcDir 'portable-fix.sh'), $fixContent, (New-Object Text.UTF8Encoding $false))

  # Boot script executed automatically by Alpine OpenRC (local.d/portfix.start)
  $bootScript = @'
#!/bin/sh
exec > /dev/ttyS0 2>&1
echo "=== PORTFIX_START ==="
if [ ! -d "/lib/modules/$(uname -r)/kernel/fs/btrfs" ]; then
  MODLOOP="$(find /media -maxdepth 3 -name 'modloop*' 2>/dev/null | head -n1)"
  if [ -n "$MODLOOP" ]; then
    echo "[..] Mounting modloop=$MODLOOP"
    mkdir -p /.modloop /lib/modules
    mount -o loop,ro "$MODLOOP" /.modloop 2>&1 || true
    mount --bind /.modloop/modules /lib/modules 2>&1 || true
    depmod -a 2>/dev/null || true
  fi
fi
echo "[..] Loading storage, USB, filesystem, and network modules..."
for m in xhci_hcd xhci_pci ehci_hcd ehci_pci ohci_hcd usb_storage uas sd_mod scsi_mod btrfs ext4 xfs f2fs vfat fat nls_cp437 nls_iso8859_1 dm_crypt af_packet e1000 e1000e virtio_net; do
  modprobe "$m" 2>/dev/null || true
done
echo "[..] Bringing up network..."
NETIF=""
for i in 1 2 3 4 5; do
  NETIF="$(ls /sys/class/net 2>/dev/null | grep -v '^lo$' | head -n1)"
  [ -n "$NETIF" ] && break
  sleep 1
done
ip link set lo up 2>/dev/null || true
if [ -n "$NETIF" ]; then
  ip link set "$NETIF" up 2>/dev/null || true
  udhcpc -i "$NETIF" -n -q -t 8 -T 3 2>&1 || true
  if ! ip -4 addr show "$NETIF" 2>/dev/null | grep -q 'inet '; then
    ip addr add 10.0.2.15/24 dev "$NETIF" 2>/dev/null || true
    ip route add default via 10.0.2.2 2>/dev/null || true
  fi
else
  echo "[..] WARNING: No network interface found! ls /sys/class/net: $(ls /sys/class/net 2>/dev/null | tr '\n' ' ')"
fi
if [ ! -s /etc/resolv.conf ] || ! grep -q '^nameserver ' /etc/resolv.conf 2>/dev/null; then
  printf 'nameserver 10.0.2.3\nnameserver 1.1.1.1\n' > /etc/resolv.conf
fi
echo "[..] Network ($NETIF): $(ip -4 -o addr show "$NETIF" 2>/dev/null | awk '{print $4}' | tr '\n' ' ')DNS=$(awk '/^nameserver/{print $2}' /etc/resolv.conf | tr '\n' ',')"
if ! grep -q 'dl-cdn.alpinelinux.org' /etc/apk/repositories 2>/dev/null; then
  VER="$(cut -d. -f1,2 /etc/alpine-release 2>/dev/null || echo 'latest-stable')"
  echo "https://dl-cdn.alpinelinux.org/alpine/v${VER}/main" >> /etc/apk/repositories
  echo "https://dl-cdn.alpinelinux.org/alpine/v${VER}/community" >> /etc/apk/repositories
fi
echo "[..] Installing Alpine helper tools (while USB drive finishes enumerating)..."
APK_OK=0
for try in 1 2 3; do
  if apk add --no-cache --no-progress bash lsblk util-linux btrfs-progs e2fsprogs dosfstools xfsprogs 2>&1; then
    APK_OK=1
    break
  fi
  echo "[..] apk retry $try failed, waiting 3s..."
  sleep 3
done
echo "[..] Waiting for target disk (/dev/sda)..."
for i in $(seq 1 20); do
  [ -b /dev/sda ] && break
  sleep 1
done
echo "[..] Running portable-fix.sh -y..."
if [ "$APK_OK" = "1" ] && [ -x /bin/bash ] && PORTFIX_NO_POWEROFF=1 PORTFIX_SKIP_DRIVERS=$__SKIP_DRIVERS__ /bin/bash /root/portable-fix.sh -y; then
  echo "=== PORTFIX_DONE ==="
else
  RC=$?
  echo "=== PORTFIX_FAIL rc=$RC apk_ok=$APK_OK ==="
fi
sync
sleep 2
poweroff -f
'@ -replace "`r`n", "`n"
  $skipFlag = if ($SkipDrivers) { '1' } else { '0' }
  $bootScript = $bootScript.Replace('$__SKIP_DRIVERS__', $skipFlag)

  if (-not ('ApkovlWriter' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.IO.Compression;
using System.Text;
public static class ApkovlWriter {
  static void WriteOctal(byte[] h, int off, int len, long val) {
    string s = Convert.ToString(val, 8).PadLeft(len - 1, '0');
    byte[] b = Encoding.ASCII.GetBytes(s);
    Array.Copy(b, 0, h, off, Math.Min(b.Length, len - 1));
    h[off + len - 1] = 0;
  }
  static byte[] MakeHeader(string name, long size, int mode, char type, string linkName) {
    byte[] h = new byte[512];
    byte[] nb = Encoding.UTF8.GetBytes(name);
    Array.Copy(nb, 0, h, 0, Math.Min(nb.Length, 100));
    WriteOctal(h, 100, 8, mode);
    WriteOctal(h, 108, 8, 0);
    WriteOctal(h, 116, 8, 0);
    WriteOctal(h, 124, 12, size);
    long now = (long)(DateTime.UtcNow - new DateTime(1970, 1, 1)).TotalSeconds;
    WriteOctal(h, 136, 12, now);
    for (int i = 148; i < 156; i++) h[i] = (byte)' ';
    h[156] = (byte)type;
    if (!string.IsNullOrEmpty(linkName)) {
      byte[] lb = Encoding.UTF8.GetBytes(linkName);
      Array.Copy(lb, 0, h, 157, Math.Min(lb.Length, 100));
    }
    byte[] magic = Encoding.ASCII.GetBytes("ustar\0");
    Array.Copy(magic, 0, h, 257, 6);
    h[263] = (byte)'0'; h[264] = (byte)'0';
    int sum = 0;
    for (int i = 0; i < 512; i++) sum += h[i];
    string cs = Convert.ToString(sum, 8).PadLeft(6, '0');
    byte[] cb = Encoding.ASCII.GetBytes(cs);
    Array.Copy(cb, 0, h, 148, 6);
    h[154] = 0; h[155] = (byte)' ';
    return h;
  }
  static void AddDir(Stream s, string path) {
    byte[] h = MakeHeader(path.EndsWith("/") ? path : path + "/", 0, 493, '5', null);
    s.Write(h, 0, 512);
  }
  static void AddFile(Stream s, string path, string content, int mode) {
    byte[] data = new UTF8Encoding(false).GetBytes(content);
    byte[] h = MakeHeader(path, data.Length, mode, '0', null);
    s.Write(h, 0, 512);
    s.Write(data, 0, data.Length);
    int pad = (512 - (data.Length % 512)) % 512;
    if (pad > 0) s.Write(new byte[pad], 0, pad);
  }
  static void AddSymlink(Stream s, string path, string target) {
    byte[] h = MakeHeader(path, 0, 511, '2', target);
    s.Write(h, 0, 512);
  }
  public static void Create(string outPath, string startScript, string fixScript) {
    using (FileStream fs = File.Create(outPath))
    using (GZipStream gz = new GZipStream(fs, CompressionMode.Compress)) {
      AddDir(gz, "etc");
      AddDir(gz, "etc/local.d");
      AddDir(gz, "etc/runlevels");
      AddDir(gz, "etc/runlevels/default");
      AddDir(gz, "root");
      AddFile(gz, "etc/local.d/portfix.start", startScript, 493); // 0755
      AddFile(gz, "root/portable-fix.sh", fixScript, 493);       // 0755
      AddSymlink(gz, "etc/runlevels/default/local", "/etc/init.d/local");
      gz.Write(new byte[1024], 0, 1024);
    }
  }
}
'@
  }

  # Create Alpine overlay (discovered automatically as localhost.apkovl.tar.gz)
  [ApkovlWriter]::Create((Join-Path $FixSrcDir 'localhost.apkovl.tar.gz'), $bootScript, $fixContent)

  if (-not ('IsoWriter' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices.ComTypes;
public static class IsoWriter {
  public static void Write(object stream, string path, int blockSize, int totalBlocks) {
    IStream s = (IStream)stream;
    byte[] buf = new byte[blockSize];
    using (FileStream fs = File.Create(path)) {
      for (int i = 0; i < totalBlocks; i++) {
        s.Read(buf, blockSize, IntPtr.Zero);
        fs.Write(buf, 0, blockSize);
      }
    }
  }
}
'@
  }
  $fsi = New-Object -ComObject IMAPI2FS.MsftFileSystemImage
  $fsi.FileSystemsToCreate = 3  # ISO9660 + Joliet
  $fsi.VolumeName = 'PORTFIX'
  $fsi.Root.AddTree($FixSrcDir, $false)
  $res = $fsi.CreateResultImage()
  if (Test-Path $outIso) { Remove-Item $outIso -Force }
  [IsoWriter]::Write($res.ImageStream, $outIso, $res.BlockSize, $res.TotalBlocks)
}

function Select-IsoFile {
  Add-Type -AssemblyName System.Windows.Forms
  $dlg = New-Object System.Windows.Forms.OpenFileDialog
  $dlg.Title = 'Select the Linux ISO file'
  $dlg.Filter = 'ISO Images (*.iso)|*.iso|All Files (*.*)|*.*'
  $downloads = Join-Path $env:USERPROFILE 'Downloads'
  if (Test-Path $downloads) { $dlg.InitialDirectory = $downloads }
  if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
    return $dlg.FileName
  }
  return $null
}

function Write-VdiToPhysicalDisk([string]$vdiPath, [int]$diskNumber, [int64]$diskSizeBytes) {
  if (-not ('VdiFlasher' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public static class VdiFlasher {
  const uint GENERIC_READ          = 0x80000000;
  const uint GENERIC_WRITE         = 0x40000000;
  const uint FILE_SHARE_READ       = 0x00000001;
  const uint FILE_SHARE_WRITE      = 0x00000002;
  const uint OPEN_EXISTING         = 3;

  [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
  static extern SafeFileHandle CreateFileW(
    string lpFileName, uint dwDesiredAccess, uint dwShareMode,
    IntPtr lpSecurityAttributes, uint dwCreationDisposition,
    uint dwFlagsAndAttributes, IntPtr hTemplateFile);

  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool SetFilePointerEx(
    SafeFileHandle hFile, long liDistanceToMove, out long lpNewFilePointer, uint dwMoveMethod);

  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool WriteFile(
    SafeFileHandle hFile, byte[] lpBuffer, uint nNumberOfBytesToWrite,
    out uint lpNumberOfBytesWritten, IntPtr lpOverlapped);

  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool FlushFileBuffers(SafeFileHandle hFile);

  static void WriteAt(SafeFileHandle h, long offset, byte[] buf, int count) {
    long newPos;
    if (!SetFilePointerEx(h, offset, out newPos, 0))
      throw new IOException("SetFilePointerEx failed at offset " + offset + " (Win32 " + Marshal.GetLastWin32Error() + ")");
    uint written;
    if (!WriteFile(h, buf, (uint)count, out written, IntPtr.Zero) || written != (uint)count)
      throw new IOException("WriteFile failed at offset " + offset + " (Win32 " + Marshal.GetLastWin32Error() + ", wrote " + written + "/" + count + ")");
  }

  public static long Flash(string vdiPath, int diskNumber, long diskSizeBytes, Action<int, long, long> onProgress) {
    using (FileStream vdi = new FileStream(vdiPath, FileMode.Open, FileAccess.Read, FileShare.Read)) {
      byte[] hdr = new byte[512];
      if (vdi.Read(hdr, 0, 512) != 512) throw new InvalidDataException("VDI header truncated.");
      uint sig = BitConverter.ToUInt32(hdr, 0x40);
      if (sig != 0xBEDA107F) throw new InvalidDataException("Invalid VDI signature: 0x" + sig.ToString("X8"));

      uint offBlocks = BitConverter.ToUInt32(hdr, 0x154);
      uint offData   = BitConverter.ToUInt32(hdr, 0x158);
      long cbDisk    = BitConverter.ToInt64(hdr, 0x170);
      uint cbBlock   = BitConverter.ToUInt32(hdr, 0x178);
      uint cBlocks   = BitConverter.ToUInt32(hdr, 0x180);

      if (cbBlock == 0 || cBlocks == 0) throw new InvalidDataException("Invalid VDI block geometry.");

      vdi.Seek(offBlocks, SeekOrigin.Begin);
      byte[] mapBytes = new byte[cBlocks * 4];
      int mapRead = 0;
      while (mapRead < mapBytes.Length) {
        int r = vdi.Read(mapBytes, mapRead, mapBytes.Length - mapRead);
        if (r <= 0) throw new InvalidDataException("VDI block map truncated.");
        mapRead += r;
      }

      uint[] map = new uint[cBlocks];
      long totalBlocks = 0;
      for (uint i = 0; i < cBlocks; i++) {
        uint entry = BitConverter.ToUInt32(mapBytes, (int)(i * 4));
        map[i] = entry;
        long physOff = (long)i * cbBlock;
        if (entry < 0xFFFFFFFE && physOff + cbBlock <= diskSizeBytes) totalBlocks++;
      }

      string devPath = @"\\.\PhysicalDrive" + diskNumber;
      using (SafeFileHandle hDisk = CreateFileW(devPath, GENERIC_READ | GENERIC_WRITE,
               FILE_SHARE_READ | FILE_SHARE_WRITE, IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero)) {
        if (hDisk.IsInvalid)
          throw new IOException("CreateFileW failed on " + devPath + " (Win32 " + Marshal.GetLastWin32Error() + ")");

        // Zero first 16 MiB and last 2 MiB (1 MiB aligned) to clear any stale GPT/MBR headers
        byte[] zeroBuf = new byte[1024 * 1024];
        long headCount = Math.Min(16L, diskSizeBytes / zeroBuf.Length);
        for (long i = 0; i < headCount; i++) {
          WriteAt(hDisk, i * zeroBuf.Length, zeroBuf, zeroBuf.Length);
        }
        long alignedEnd = (diskSizeBytes / zeroBuf.Length) * zeroBuf.Length;
        if (alignedEnd >= 2L * zeroBuf.Length) {
          WriteAt(hDisk, alignedEnd - 2L * zeroBuf.Length, zeroBuf, zeroBuf.Length);
          WriteAt(hDisk, alignedEnd - 1L * zeroBuf.Length, zeroBuf, zeroBuf.Length);
        }

        int maxRunBlocks = (int)Math.Max(1, Math.Min(8, (8 * 1024 * 1024) / cbBlock));
        byte[] buf = new byte[maxRunBlocks * cbBlock];
        long totalBytes = totalBlocks * cbBlock;
        long writtenBytes = 0;
        long sinceFlush = 0;
        int lastReportedPct = -1;

        for (uint i = 0; i < cBlocks; ) {
          uint entry = map[i];
          long physOff = (long)i * cbBlock;
          if (entry >= 0xFFFFFFFE || physOff + cbBlock > diskSizeBytes) {
            i++;
            continue;
          }

          uint startBlock = i;
          int runBlocks = 0;
          while (runBlocks < maxRunBlocks && startBlock + (uint)runBlocks < cBlocks) {
            uint nextIdx = startBlock + (uint)runBlocks;
            uint nextEntry = map[nextIdx];
            long nextPhysOff = (long)nextIdx * cbBlock;
            if (nextEntry >= 0xFFFFFFFE || nextPhysOff + cbBlock > diskSizeBytes) break;

            long vdiOff = (long)offData + (long)nextEntry * cbBlock;
            vdi.Seek(vdiOff, SeekOrigin.Begin);
            int dstOff = runBlocks * (int)cbBlock;
            int got = 0;
            while (got < (int)cbBlock) {
              int r = vdi.Read(buf, dstOff + got, (int)cbBlock - got);
              if (r <= 0) throw new IOException("Unexpected EOF reading VDI block " + nextIdx);
              got += r;
            }
            runBlocks++;
          }

          i = startBlock + (uint)runBlocks;
          int writeLen = runBlocks * (int)cbBlock;
          WriteAt(hDisk, (long)startBlock * cbBlock, buf, writeLen);
          writtenBytes += writeLen;
          sinceFlush += writeLen;

          if (sinceFlush >= 64L * 1024 * 1024) {
            FlushFileBuffers(hDisk);
            sinceFlush = 0;
          }

          int pct = totalBytes > 0 ? (int)((writtenBytes * 100L) / totalBytes) : 100;
          if (onProgress != null && (pct >= lastReportedPct + 2 || writtenBytes == totalBytes)) {
            lastReportedPct = pct;
            onProgress(pct, writtenBytes, totalBytes);
          }
        }

        FlushFileBuffers(hDisk);
        return writtenBytes;
      }
    }
  }
}
'@
  }

  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $state = @{ warnedSlow = $false }
  $callback = [Action[int, long, long]]{
    param($pct, $done, $tot)
    $dMB = [math]::Round($done / 1MB)
    $tMB = [math]::Round($tot / 1MB)
    $elapsed = [math]::Max(0.1, $sw.Elapsed.TotalSeconds)
    $mbps = [math]::Round(($done / 1MB) / $elapsed, 1)
    $remMB = ($tot - $done) / 1MB
    $etaStr = if ($mbps -gt 0.05 -and $remMB -gt 0) {
      $etaSec = [int][math]::Round($remMB / $mbps)
      if ($etaSec -ge 60) { ", ~$([math]::Round($etaSec / 60, 1))m left" } else { ", ~${etaSec}s left" }
    } else { "" }
    Write-Host ("  [..] Flashing USB: {0}% ({1} / {2} MB @ {3} MB/s{4})" -f $pct, $dMB, $tMB, $mbps, $etaStr) -ForegroundColor Gray
    if (-not $state.warnedSlow -and $elapsed -ge 15 -and $mbps -lt 3.0) {
      $state.warnedSlow = $true
      Write-Warn "This USB flash drive has a slow sustained write speed (~$mbps MB/s). Flashing will still complete reliably; a USB 3.0 drive or USB SSD is much faster."
    }
  }
  $bytesWritten = [VdiFlasher]::Flash($vdiPath, $diskNumber, $diskSizeBytes, $callback)
  $sw.Stop()
  $mbWritten = [math]::Round($bytesWritten / 1MB, 1)
  $secs = [math]::Round($sw.Elapsed.TotalSeconds, 1)
  Write-Ok "Flashed $mbWritten MB to Disk $diskNumber in ${secs}s."
}

function Get-VmResources {
  $csInfo      = Get-CimInstance Win32_ComputerSystem
  $osInfo      = Get-CimInstance Win32_OperatingSystem
  $logicalCpus = [int]$env:NUMBER_OF_PROCESSORS
  $totalMB     = [int][math]::Floor($csInfo.TotalPhysicalMemory / 1MB)
  $freeMB      = [int][math]::Floor($osInfo.FreePhysicalMemory / 1KB)
  $round256    = { param($v) [int]([math]::Floor($v / 256) * 256) }

  # Installer / Verify VM
  $rawRam = [math]::Min(8192, [math]::Min([math]::Floor($totalMB * 0.50), [math]::Floor($freeMB * 0.75)))
  $ramMB  = [math]::Max(2048, (& $round256 $rawRam))
  if ($totalMB -le 4096) { $ramMB = [math]::Min($ramMB, 2048) }
  $cpus   = if ($logicalCpus -le 2) { 1 } else { [math]::Min(6, [math]::Max(2, [int][math]::Floor($logicalCpus / 2))) }
  $vramMB = if ($totalMB -ge 7168) { 128 } else { 64 }

  # Phase 2 (Headless Alpine Rescue VM, with /tmp on tmpfs)
  $rawFixRam = [math]::Min(3072, [math]::Floor($freeMB * 0.50))
  $fixRamMB  = [math]::Max(1024, (& $round256 $rawFixRam))
  $fixCpus   = [math]::Min(2, $cpus)

  return [pscustomobject]@{
    TotalMB     = $totalMB
    FreeMB      = $freeMB
    LogicalCpus = $logicalCpus
    RamMB       = $ramMB
    Cpus        = $cpus
    VramMB      = $vramMB
    FixRamMB    = $fixRamMB
    FixCpus     = $fixCpus
    LowRam      = ($freeMB -lt 2560)
  }
}

# ---------------- Main ----------------
Write-Banner

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
  Write-Info 'Requesting Administrator privileges...'
  $elevArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
  if ($TestMode) {
    $elevArgs += '-TestMode'
    $elevArgs += '-TestDiskSizeGB'
    $elevArgs += "$TestDiskSizeGB"
  }
  if ($FixOnly) { $elevArgs += '-FixOnly' }
  if ($SkipDrivers) { $elevArgs += '-SkipDrivers' }
  try {
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $elevArgs | Out-Null
    exit 0
  } catch {
    Write-Warn 'Administrator permission was denied or cancelled.'
    Read-Host 'Press Enter to exit'
    exit 1
  }
}
if (-not (Test-Path $FixScript)) {
  throw "Missing portable-fix.sh next to this script ($FixScript)."
}

New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
try { Start-Transcript -Path $LogFile -Force | Out-Null } catch {}

$totalSteps = 8
$resuming   = $false
$TargetDisk = $null
$IsoPath    = $null

# Check if we are auto-resuming after a Hypervisor Platform reboot
if (Test-Path $ResumeFile) {
  try {
    $saved = Get-Content $ResumeFile -Raw | ConvertFrom-Json
    $match = @(Get-Disk | Where-Object {
      -not $_.IsBoot -and -not $_.IsSystem -and
      $_.FriendlyName -eq $saved.FriendlyName -and
      [int64]$_.Size -eq [int64]$saved.Size -and
      ((-not $saved.SerialNumber) -or ($_.SerialNumber -eq $saved.SerialNumber))
    })
    if ($match.Count -eq 1 -and (Test-Path $saved.IsoPath) -and $saved.Confirmed) {
      $TargetDisk = $match[0]
      $IsoPath    = $saved.IsoPath
      $resuming   = $true
      Clear-ResumeState
      Write-Ok "Resuming automatically after reboot!"
      Write-Ok "Drive : Disk $($TargetDisk.Number) - $($TargetDisk.FriendlyName)"
      Write-Ok "ISO   : $IsoPath"
    } else {
      Clear-ResumeState
    }
  } catch {
    Clear-ResumeState
  }
}

# Step 1: Target drive selection (always let the user choose; skipped in -TestMode)
if (-not $resuming) {
  if ($TestMode) {
    Write-Step 1 $totalSteps 'Target drive (TEST MODE)'
    $TargetDisk = [pscustomobject]@{
      Number       = -1
      FriendlyName = "Virtual Test Disk (test-ssd.vdi)"
      BusType      = 'VDI'
      Size         = [int64]$TestDiskSizeGB * 1GB
    }
    Write-Ok "TEST MODE: Will create a dynamic $TestDiskSizeGB GB virtual disk at:"
    Write-Host "       $TestVdi" -ForegroundColor Gray
    Write-Ok 'No physical drives will be erased or modified.'
  } else {
    Write-Step 1 $totalSteps 'Select the target removable / external drive'
    $candidates = @(Get-Disk | Where-Object { -not $_.IsBoot -and -not $_.IsSystem -and $_.OperationalStatus -ne 'Lost Communication' } | Sort-Object @{Expression={$_.BusType -ne 'USB'}}, Number)
    if ($candidates.Count -eq 0) {
      Write-Warn 'No removable or secondary drives detected. Plug in your external SSD/USB drive and re-run.'
      Read-Host 'Press Enter to exit'
      exit 1
    }

    Write-Host '  Internal Windows / boot drives are hidden for safety.' -ForegroundColor DarkGray
    Write-Host ''
    for ($i = 0; $i -lt $candidates.Count; $i++) {
      $d = $candidates[$i]
      $sz = [math]::Round($d.Size / 1GB, 1)
      $vols = @(Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue | Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter -or $_.FileSystemLabel })
      $volInfo = ($vols | ForEach-Object {
        $lbl = if ($_.FileSystemLabel) { $_.FileSystemLabel } else { 'No Label' }
        $dl  = if ($_.DriveLetter) { "$($_.DriveLetter):" } else { 'no-letter' }
        "$dl ($lbl)"
      }) -join ', '
      if (-not $volInfo) { $volInfo = $d.PartitionStyle }
      $flags = @()
      if ($d.BusType -eq 'USB') { $flags += '[USB]' } else { $flags += '[NOT-USB!]' }
      if (Test-DiskHasWindows $d.Number) { $flags += '[HAS WINDOWS!]' }
      $flagStr = ($flags -join ' ') + ' '
      $color = if ($flags -contains '[HAS WINDOWS!]') { 'Red' } elseif ($flags -contains '[NOT-USB!]') { 'Yellow' } else { 'White' }
      Write-Host ("  [{0}] {1}Disk {2} | {3} | {4} | {5} GB | {6}" -f ($i + 1), $flagStr, $d.Number, $d.FriendlyName, $d.BusType, $sz, $volInfo) -ForegroundColor $color
    }
    Write-Host ''

    $choice = 0
    if ($DiskNumber -ge 0) {
      $matched = $candidates | Where-Object { $_.Number -eq $DiskNumber } | Select-Object -First 1
      if (-not $matched) { throw "Disk $DiskNumber was not found among eligible non-system drives." }
      $TargetDisk = $matched
      Write-Ok "Selected (CLI/GUI): Disk $($TargetDisk.Number) - $($TargetDisk.FriendlyName)"
    } else {
      while ($choice -lt 1 -or $choice -gt $candidates.Count) {
        $raw = Read-Host "  Enter drive number to use (1-$($candidates.Count))"
        [void][int]::TryParse($raw, [ref]$choice)
      }
      $TargetDisk = $candidates[$choice - 1]
      Write-Ok "Selected: Disk $($TargetDisk.Number) - $($TargetDisk.FriendlyName)"
    }
  }

  # Step 2: ISO selection (skipped in -FixOnly)
  if (-not $FixOnly) {
    Write-Step 2 $totalSteps 'Select the Linux ISO file'
    if ($IsoFile -and (Test-Path $IsoFile)) {
      $IsoPath = $IsoFile
      Write-Ok "Selected ISO (CLI/GUI): $IsoPath"
    } else {
      Write-Info 'Opening file picker (defaulting to Downloads)...'
      $IsoPath = Select-IsoFile
      if (-not $IsoPath) {
        $manual = (Read-Host '  No file picked. Paste full ISO path (or press Enter to cancel)').Trim().Trim('"')
        if (-not $manual -or -not (Test-Path $manual)) {
          Write-Warn 'Cancelled - no ISO selected.'
          exit 0
        }
        $IsoPath = $manual
      }
      Write-Ok "Selected ISO: $IsoPath"
    }
    if (-not $AutoConfirm) {
      if (-not (Test-IsoChecksum $IsoPath)) {
        Write-Warn 'Cancelled due to ISO checksum mismatch.'
        try { Stop-Transcript | Out-Null } catch {}
        exit 0
      }
    }
  } else {
    Write-Step 2 $totalSteps 'Select the Linux ISO file (skipped - FIX-ONLY mode)'
    Write-Ok 'Skipping ISO selection and disk erase — will only re-run Phase 2.'
  }

  # Pre-flight BitLocker notice on C: (informational only)
  try {
    $bl = (New-Object -ComObject Shell.Application).NameSpace('C:').Self.ExtendedProperty('System.Volume.BitLockerProtection')
    if ($bl -eq 1) {
      Write-Info 'Note: BitLocker is ON for C:. This does not affect Windows booting; Linux simply will not be able to read C: without your recovery key.'
    }
  } catch {}

  # Single irreversible-action safety confirmation (skipped in -TestMode and -FixOnly)
  $TargetSizeGB = [math]::Round($TargetDisk.Size / 1GB, 1)
  if (-not $TestMode -and -not $FixOnly) {
    $IsoSizeGB = [math]::Round((Get-Item $IsoPath).Length / 1GB, 2)
    $serial = if ($TargetDisk.SerialNumber) { $TargetDisk.SerialNumber.Trim() } else { 'N/A' }
    Write-Host ''
    Write-Host '  ===================== ONE-TIME CONFIRMATION ===================' -ForegroundColor Red
    Write-Host "  ERASE DRIVE : Disk $($TargetDisk.Number) - $($TargetDisk.FriendlyName) ($TargetSizeGB GB, $($TargetDisk.BusType))" -ForegroundColor White
    Write-Host "  SERIAL NO.  : $serial" -ForegroundColor Gray
    Write-Host "  INSTALL ISO : $(Split-Path -Leaf $IsoPath) ($IsoSizeGB GB)" -ForegroundColor White
    if ($TargetDisk.BusType -ne 'USB') {
      Write-Host '  [WARNING]   : This drive is NOT connected over USB! Double-check it!' -ForegroundColor Yellow
    }
    if (Test-DiskHasWindows $TargetDisk.Number) {
      Write-Host '  [DANGER]    : This drive appears to contain a Windows installation!' -ForegroundColor Red
    }
    Write-Host '  ALL DATA ON THE SELECTED DRIVE WILL BE PERMANENTLY DELETED!' -ForegroundColor Red
    Write-Host '  After this, everything runs automatically until the VM opens.' -ForegroundColor Green
    Write-Host '  ===============================================================' -ForegroundColor Red
    if (-not $AutoConfirm) {
      $confirm = (Read-Host '  Type ERASE to start (anything else cancels)').Trim()
      if ($confirm -cne 'ERASE') {
        Write-Warn 'Cancelled by user. Nothing was changed.'
        try { Stop-Transcript | Out-Null } catch {}
        exit 0
      }
    } else {
      Write-Ok 'Confirmed via GUI (-AutoConfirm).'
    }
  } elseif ($TestMode) {
    Write-Ok "TEST MODE: Skipping ERASE prompt (using virtual $TestDiskSizeGB GB .vdi)."
  } else {
    Write-Ok "FIX-ONLY: Disk $($TargetDisk.Number) will NOT be erased; only Phase 2 will run."
  }
}

$TargetSizeGB = [math]::Round($TargetDisk.Size / 1GB, 1)

# Detect removable USB flash media (runs on both fresh and reboot-resumed runs)
$isRemovableFlash = $false
if (-not $TestMode -and $TargetDisk.Number -ge 0) {
  try {
    $dd = Get-CimInstance Win32_DiskDrive -Filter "Index=$($TargetDisk.Number)" -ErrorAction SilentlyContinue
    if ($dd -and $dd.MediaType -match 'Removable') {
      $isRemovableFlash = $true
      Write-Warn 'Detected a removable USB flash drive (slower than a USB SSD).'
      if (-not $SkipDrivers) {
        $SkipDrivers = $true
        Write-Info 'Auto-enabling --skip-drivers to reduce writes and prevent flash-drive I/O errors.'
      }
      Write-Info 'Will install to a fast local VDI first, then sparse-flash directly to the USB drive (most reliable).'
    }
  } catch {}
}

# Step 3: Virtualization & auto-enable WHP with RunOnce auto-resume
Write-Step 3 $totalSteps 'Checking Windows virtualization'
$cs  = Get-CimInstance Win32_ComputerSystem
$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
if (-not $cpu.VirtualizationFirmwareEnabled -and -not $cs.HypervisorPresent) {
  Write-Warn 'CPU virtualization (VT-x / AMD-V / SVM) appears disabled in BIOS. Enable it and re-run.'
  Read-Host 'Press Enter to exit'
  exit 1
}
Write-Ok 'Hardware virtualization is available.'

if ($cs.HypervisorPresent) {
  $whp = (Get-WindowsOptionalFeature -Online -FeatureName HypervisorPlatform).State
  if ($whp -ne 'Enabled') {
    Write-Info 'Enabling Windows Hypervisor Platform automatically...'
    Enable-WindowsOptionalFeature -Online -FeatureName HypervisorPlatform -All -NoRestart | Out-Null
    if (-not $TestMode -and -not $FixOnly) {
      Save-ResumeState -disk $TargetDisk -isoPath $IsoPath
      Write-Ok 'Windows Hypervisor Platform enabled. Auto-resume scheduled for next login.'
      Write-Host ''
      Write-Host '  A one-time restart is required. This script will AUTO-START after login!' -ForegroundColor Cyan
    } elseif ($TestMode) {
      Write-Ok 'Windows Hypervisor Platform enabled. Restart, then re-run with -TestMode.'
    } else {
      Write-Ok 'Windows Hypervisor Platform enabled. Restart, then re-run with -FixOnly.'
    }
    $rb = (Read-Host '  Restart now? [Y/n]').Trim()
    if ($rb -eq '' -or $rb -match '^(y|yes)$') {
      Restart-Computer -Force
    }
    exit 0
  }
  Write-Ok 'Windows Hypervisor Platform is enabled.'
}

# Step 4: Auto-install VirtualBox if missing
Write-Step 4 $totalSteps 'Ensuring VirtualBox is installed'
if (-not (Test-Path $VbmPath)) {
  if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    Write-Warn 'winget not found. Install VirtualBox from https://www.virtualbox.org/ and re-run.'
    Read-Host 'Press Enter to exit'
    exit 1
  }
  Write-Info 'Installing Oracle VirtualBox via winget (automatic)...'
  & winget install --id Oracle.VirtualBox -e --silent --accept-package-agreements --accept-source-agreements --disable-interactivity
  if (-not (Test-Path $VbmPath)) {
    Write-Warn 'VirtualBox installation failed. Please install it manually and re-run.'
    Read-Host 'Press Enter to exit'
    exit 1
  }
  Write-Ok 'VirtualBox installed.'
} else {
  Write-Ok 'VirtualBox is already installed.'
}

# Step 5: Build helper ISO, fetch Alpine rescue ISO & prepare target disk
$disabledAutomount = $false
$diskSetOffline    = $false
$useVdiFlash       = $false
Write-Step 5 $totalSteps 'Preparing helper disc, Alpine rescue ISO, and target disk'
New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
# Clean up any leftover temp VMs/DVD locks from a previous interrupted run
$ErrorActionPreference = 'Continue'
foreach ($oldVm in @(@{n=$VmName; d=$VmDir}, @{n=$FixVmName; d=$FixVmDir}, @{n=$VerifyName; d=$VerifyDir})) {
  if ((& $VbmPath list runningvms) -match "`"$($oldVm.n)`"") {
    Write-Info "Stopping leftover VM '$($oldVm.n)' from a previous run..."
    & $VbmPath controlvm $oldVm.n poweroff 2>$null | Out-Null
    Start-Sleep -Seconds 2
  }
  if ((& $VbmPath list vms) -match "`"$($oldVm.n)`"") {
    [void](Remove-VmSafely -name $oldVm.n -dir $oldVm.d -DetachPort0)
  }
}
& $VbmPath closemedium dvd $FixIso 2>$null | Out-Null
$ErrorActionPreference = 'Stop'
Build-PortfixIso -sourceScript $FixScript -outIso $FixIso
Write-Ok 'Helper ISO (portfix.iso + localhost.apkovl.tar.gz) created.'
$hasAlpine = Get-AlpineVirtIso -destPath $AlpineIso

if ($TestMode) {
  if ($FixOnly) {
    if (-not (Test-Path $TestVdi)) {
      throw "TEST MODE + FIX-ONLY: Existing test disk not found at $TestVdi. Run -TestMode first."
    }
    Write-Ok "TEST MODE + FIX-ONLY: Reusing existing virtual disk ($TestVdi)."
  } else {
    $ErrorActionPreference = 'Continue'
    & $VbmPath closemedium disk $TestVdi --delete 2>$null | Out-Null
    $ErrorActionPreference = 'Stop'
    if (Test-Path $TestVdi) { Remove-Item $TestVdi -Force }
    $sizeMB = $TestDiskSizeGB * 1024
    Write-Info "TEST MODE: Creating dynamic ${TestDiskSizeGB} GB virtual disk ($TestVdi)..."
    & $VbmPath createmedium disk --filename $TestVdi --size $sizeMB --format VDI --variant Standard | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Failed to create test VDI disk.' }
    Write-Ok "Test VDI created ($TestVdi)."
  }
  $verifyDisk = $null
} else {
  $verifyDisk = Get-Disk -Number $TargetDisk.Number -ErrorAction Stop
  if ($verifyDisk.IsBoot -or $verifyDisk.IsSystem -or $verifyDisk.FriendlyName -ne $TargetDisk.FriendlyName -or [int64]$verifyDisk.Size -ne [int64]$TargetDisk.Size) {
    throw 'Target disk identity changed unexpectedly! Aborting for safety.'
  }

  if ($FixOnly) {
    Write-Info "FIX-ONLY: Keeping existing partitions on Disk $($verifyDisk.Number) ($($verifyDisk.FriendlyName))."
    try {
      Set-Disk -Number $verifyDisk.Number -IsOffline $true -ErrorAction Stop
      $diskSetOffline = $true
      Write-Ok "Disk $($verifyDisk.Number) set offline for exclusive VM access."
    } catch {
      Write-Warn "Removable flash drive cannot be set offline in Windows ($($_.Exception.Message.Trim()))."
      Write-Info 'Temporarily disabling Windows automount (mountvol /N) — please do not plug/unplug other USB drives until Step 8 finishes.'
      & mountvol /N 2>$null | Out-Null
      $disabledAutomount = $true
      Write-Ok "Disk $($verifyDisk.Number) ready for VM access (automount paused)."
    }
  } else {
    if (-not $isRemovableFlash) {
      Write-Info "Wiping Disk $($verifyDisk.Number) ($($verifyDisk.FriendlyName))..."
      if ($verifyDisk.IsOffline) { Set-Disk -Number $verifyDisk.Number -IsOffline $false }
      if ($verifyDisk.PartitionStyle -ne 'RAW') {
        Clear-Disk -Number $verifyDisk.Number -RemoveData -RemoveOEM -Confirm:$false
      }
      try {
        Set-Disk -Number $verifyDisk.Number -IsOffline $true -ErrorAction Stop
        $diskSetOffline = $true
        Write-Ok "Disk $($verifyDisk.Number) wiped and set offline for exclusive VM access."
      } catch {
        $isRemovableFlash = $true
        Write-Warn "Removable media cannot be set offline in Windows ($($_.Exception.Message.Trim()))."
      }
    }

    if ($isRemovableFlash) {
      $useVdiFlash = $true
      $tempRoot = [IO.Path]::GetPathRoot($WorkDir)
      $driveInfo = Get-PSDrive -Name ($tempRoot.TrimEnd('\').TrimEnd(':')) -ErrorAction SilentlyContinue
      if ($driveInfo) {
        $freeGB = [math]::Round($driveInfo.Free / 1GB, 1)
        if ($freeGB -lt 12) {
          throw "Need at least 12 GB free on $tempRoot to stage the removable USB install (only $freeGB GB free)."
        } elseif ($freeGB -lt 16) {
          Write-Warn "Only $freeGB GB free on $tempRoot — large distros may need ~10-14 GB temporarily."
        }
      }
      $ErrorActionPreference = 'Continue'
      & $VbmPath closemedium disk $FlashVdi --delete 2>$null | Out-Null
      $ErrorActionPreference = 'Stop'
      if (Test-Path $FlashVdi) { Remove-Item $FlashVdi -Force }
      $flashSizeMB = [int][math]::Floor($verifyDisk.Size / 1MB)
      Write-Info "Creating dynamic staging VDI (${flashSizeMB} MB) at $FlashVdi..."
      & $VbmPath createmedium disk --filename $FlashVdi --size $flashSizeMB --format VDI --variant Standard | Out-Null
      if ($LASTEXITCODE -ne 0) { throw 'Failed to create staging VDI disk.' }
      Write-Ok "Removable flash drive will install to fast local VDI first, then sparse-flash directly to Disk $($verifyDisk.Number)."
    }
  }
}

try {
# Auto-detect VM shutdown helper (used by Steps 6, 7, and 8)
function Get-VmState([string]$name) {
  $info = & $VbmPath showvminfo $name --machinereadable 2>$null
  if ($LASTEXITCODE -ne 0 -or -not $info) { return 'unknown' }
  $line = $info | Where-Object { $_ -match '^VMState=' } | Select-Object -First 1
  if ($line -match '^VMState="([^"]+)"') { return $Matches[1] }
  return 'unknown'
}

# Step 6: Create & launch UEFI VirtualBox VM + auto-watch for shutdown (skipped in -FixOnly)
if (-not $FixOnly) {
Write-Step 6 $totalSteps 'Launching UEFI VirtualBox VM'
$ErrorActionPreference = 'Continue'
if ((& $VbmPath list vms) -match "`"$VmName`"") {
  & $VbmPath unregistervm $VmName --delete | Out-Null
}
$ErrorActionPreference = 'Stop'
if (Test-Path $VmDir) { Remove-Item $VmDir -Recurse -Force }

$res = Get-VmResources
Write-Info "Host resources: $([math]::Round($res.TotalMB / 1024, 1)) GB RAM total, $([math]::Round($res.FreeMB / 1024, 1)) GB free, $($res.LogicalCpus) logical CPUs."
if ($res.LowRam) {
  Write-Warn "Low free RAM ($([math]::Round($res.FreeMB / 1024, 1)) GB free). Consider closing heavy apps or browser tabs for a smoother install."
}
Write-Info "Allocating installer VM: $($res.RamMB) MB RAM, $($res.Cpus) CPU(s), $($res.VramMB) MB VRAM."

& $VbmPath createvm --name $VmName --ostype Linux_64 --register | Out-Null
& $VbmPath modifyvm $VmName --firmware efi --memory $($res.RamMB) --cpus $($res.Cpus) --ioapic on `
  --graphicscontroller vmsvga --vram $($res.VramMB) --nic1 nat --audio-enabled off `
  --usb-xhci on --mouse usbtablet --boot1 dvd --boot2 disk --boot3 none --boot4 none | Out-Null
& $VbmPath storagectl $VmName --name SATA --add sata --controller IntelAhci --portcount 3 --hostiocache on | Out-Null
if ($TestMode) {
  $diskMedium = $TestVdi
} elseif ($useVdiFlash) {
  $diskMedium = $FlashVdi
} else {
  $diskMedium = "$VmDir\ssd-raw.vmdk"
  $ErrorActionPreference = 'Continue'
  & $VbmPath closemedium disk $diskMedium --delete 2>$null | Out-Null
  $ErrorActionPreference = 'Stop'
  if (Test-Path $diskMedium) { Remove-Item $diskMedium -Force }
  & $VbmPath createmedium disk --filename $diskMedium --format VMDK --variant RawDisk `
    --property "RawDrive=\\.\PhysicalDrive$($verifyDisk.Number)" | Out-Null
  if ($LASTEXITCODE -ne 0) { throw 'Failed to create raw disk pointer for VirtualBox.' }
}
& $VbmPath storageattach $VmName --storagectl SATA --port 0 --device 0 --type hdd --medium $diskMedium | Out-Null
& $VbmPath storageattach $VmName --storagectl SATA --port 1 --device 0 --type dvddrive --medium $IsoPath | Out-Null
& $VbmPath storageattach $VmName --storagectl SATA --port 2 --device 0 --type dvddrive --medium $FixIso | Out-Null

& $VbmPath startvm $VmName --type gui | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Failed to start VirtualBox VM.' }
Write-Ok "VM running ($($res.RamMB) MB RAM, $($res.Cpus) CPU(s), $($res.VramMB) MB VRAM, UEFI mode)."

Write-Host ''
Write-Host '================ PHASE 1: INSTALL LINUX IN THE VM ================' -ForegroundColor Cyan
Write-Host "  1. Run the Linux installer on the ONLY disk (VBOX HARDDISK, $TargetSizeGB GB)." -ForegroundColor White
Write-Host '  2. When the installer finishes, simply SHUT DOWN the VM' -ForegroundColor White
Write-Host '     (uncheck "Restart now" and shut down, OR close the VM window).' -ForegroundColor Gray
if ($hasAlpine) {
  Write-Host '  3. No terminal or commands needed! As soon as the VM shuts down,' -ForegroundColor Green
  Write-Host '     Phase 2 runs the portability fix automatically in the background.' -ForegroundColor Green
} else {
  Write-Host '  3. (Alpine rescue ISO unavailable) Before shutting down, run:' -ForegroundColor Yellow
  Write-Host '     sudo mkdir -p /tmp/pf && sudo mount -L PORTFIX /tmp/pf && sudo bash /tmp/pf/portable-fix.sh -y' -ForegroundColor Yellow
}
Write-Host '==================================================================' -ForegroundColor Cyan
Write-Host ''
Write-Info 'Watching installer VM... Phase 2 starts automatically when it shuts down.'

$ErrorActionPreference = 'Continue'
Start-Sleep -Seconds 5
while ($true) {
  $state = Get-VmState $VmName
  if ($state -in @('poweroff', 'aborted', 'saved', 'unknown')) { break }
  Start-Sleep -Milliseconds 500
}
Write-Ok "Installer VM closed (state: $state)! Waiting for VirtualBox to release locks..."
Start-Sleep -Seconds 2
[void](Remove-VmSafely -name $VmName -dir $VmDir -DetachPort0)
} else {
  Write-Step 6 $totalSteps 'Launching UEFI VirtualBox VM (skipped - FIX-ONLY mode)'
  Write-Ok 'Proceeding directly to headless Phase 2 portability fix.'
}

# Step 7: Phase 2 - 100% automatic headless portability fix via Alpine rescue VM
Write-Step 7 $totalSteps 'Applying portability fix automatically (headless)'
$portfixOk = $false
if ($hasAlpine) {
  if (Test-Path $SerialLog) { Remove-Item $SerialLog -Force -ErrorAction SilentlyContinue }
  [void](Remove-VmSafely -name $FixVmName -dir $FixVmDir -DetachPort0)

  $fixRes = Get-VmResources
  Write-Info "Allocating Phase 2 rescue VM: $($fixRes.FixRamMB) MB RAM, $($fixRes.FixCpus) CPU(s) ($([math]::Round($fixRes.FreeMB / 1024, 1)) GB free on host)."
  $fixDisk = if ($TestMode) { $TestVdi } elseif ($useVdiFlash) { $FlashVdi } else { "$FixVmDir\ssd-raw.vmdk" }
  & $VbmPath createvm --name $FixVmName --ostype Linux_64 --register | Out-Null
  & $VbmPath modifyvm $FixVmName --firmware efi --memory $($fixRes.FixRamMB) --cpus $($fixRes.FixCpus) --ioapic on `
    --graphicscontroller vmsvga --vram 16 --nic1 nat --nictype1 virtio --usb-xhci on --audio-enabled off `
    --boot1 dvd --boot2 none --boot3 none --boot4 none `
    --uart1 0x3F8 4 --uartmode1 file $SerialLog | Out-Null

  & $VbmPath storagectl $FixVmName --name SATA --add sata --controller IntelAhci --portcount 3 --hostiocache on | Out-Null
  if (-not $TestMode -and -not $useVdiFlash) {
    $ErrorActionPreference = 'Continue'
    & $VbmPath closemedium disk $fixDisk --delete 2>$null | Out-Null
    if (Test-Path $fixDisk) { Remove-Item $fixDisk -Force }
    & $VbmPath createmedium disk --filename $fixDisk --format VMDK --variant RawDisk `
      --property "RawDrive=\\.\PhysicalDrive$($verifyDisk.Number)" | Out-Null
    if ($LASTEXITCODE -ne 0) {
      Write-Warn 'Could not attach raw disk to headless fix VM.'
    }
  }
  & $VbmPath storageattach $FixVmName --storagectl SATA --port 0 --device 0 --type hdd --medium $fixDisk | Out-Null
  & $VbmPath storageattach $FixVmName --storagectl SATA --port 1 --device 0 --type dvddrive --medium $AlpineIso | Out-Null
  & $VbmPath storageattach $FixVmName --storagectl SATA --port 2 --device 0 --type dvddrive --medium $FixIso | Out-Null

  Write-Info 'Booting headless Alpine rescue OS (~15-30s)...'
  & $VbmPath startvm $FixVmName --type headless | Out-Null
  if ($LASTEXITCODE -eq 0) {
    $seenLen = 0
    $lineBuf = ''
    $started = $false
    $bootStart = Get-Date
    $lastBeat = $bootStart
    $deadline = $bootStart.AddMinutes(10)
    Start-Sleep -Seconds 3
    while ((Get-Date) -lt $deadline) {
      if (Test-Path $SerialLog) {
        try {
          $fs = [IO.File]::Open($SerialLog, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
          if ($fs.Length -gt $seenLen) {
            $fs.Seek($seenLen, [IO.SeekOrigin]::Begin) | Out-Null
            $buf = New-Object byte[] ($fs.Length - $seenLen)
            $read = $fs.Read($buf, 0, $buf.Length)
            $seenLen += $read
            $lineBuf += [Text.Encoding]::UTF8.GetString($buf, 0, $read)
            $parts = $lineBuf -split "`n"
            $lineBuf = $parts[$parts.Length - 1]
            for ($idx = 0; $idx -lt $parts.Length - 1; $idx++) {
              $clean = ($parts[$idx] -replace '\x1b\[[0-9;?=]*[A-Za-z]', '' -replace '\x1b[78]', '' -replace '[\x00-\x08\x0B-\x1F]', '').TrimEnd()
              if (-not $started) {
                if ($clean -match 'PORTFIX_START') {
                  $started = $true
                  Write-Ok 'Alpine rescue OS booted! Running automatic portability fix...'
                }
              } elseif ($clean.Trim().Length -gt 0) {
                Write-Host "  $clean" -ForegroundColor DarkGray
              }
            }
          }
          $fs.Close()
        } catch {}
      }
      if (-not $started -and ((Get-Date) - $lastBeat).TotalSeconds -ge 10) {
        $lastBeat = Get-Date
        $secs = [int]($lastBeat - $bootStart).TotalSeconds
        Write-Info "Still booting headless Alpine rescue OS (${secs}s)..."
      }
      $fsState = Get-VmState $FixVmName
      if ($fsState -in @('poweroff', 'aborted', 'saved', 'unknown')) { break }
      Start-Sleep -Milliseconds 750
    }
    if ($started -and $lineBuf) {
      $clean = ($lineBuf -replace '\x1b\[[0-9;?=]*[A-Za-z]', '' -replace '\x1b[78]', '' -replace '[\x00-\x08\x0B-\x1F]', '').TrimEnd()
      if ($clean.Trim().Length -gt 0) {
        Write-Host "  $clean" -ForegroundColor DarkGray
      }
    }
    if ((Get-VmState $FixVmName) -eq 'running') {
      Write-Warn 'Headless fix timed out after 10 minutes; powering off VM.'
      & $VbmPath controlvm $FixVmName poweroff 2>$null | Out-Null
    }
    Start-Sleep -Seconds 2
    if (Test-Path $SerialLog) {
      $fullSerial = Get-Content $SerialLog -Raw -ErrorAction SilentlyContinue
      if ($fullSerial -match 'PORTFIX_DONE') {
        $portfixOk = $true
        Write-Host ''
        Write-Ok 'Portability fix completed automatically!'
      } else {
        Write-Host ''
        Write-Warn "Portability fix did not report PORTFIX_DONE. Full log: $SerialLog"
        Write-Host '  --- Last 20 lines of portfix-serial.log ---' -ForegroundColor DarkYellow
        Get-Content $SerialLog -Tail 20 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
      }
    }
  } else {
    Write-Warn 'Failed to start headless Alpine rescue VM.'
  }
  [void](Remove-VmSafely -name $FixVmName -dir $FixVmDir -DetachPort0)
} else {
  Write-Info 'Skipped automatic Phase 2 because Alpine rescue ISO could not be downloaded.'
}
$ErrorActionPreference = 'Stop'

# Step 8: Fully automatic cleanup & SSD restore
Write-Step 8 $totalSteps 'Cleaning up temporary files and finishing'

Clear-ResumeState
Remove-Item $FixSrcDir -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item $FixIso -Force -ErrorAction SilentlyContinue

if ($TestMode) {
  Write-Host ''
  Write-Host '================================================================' -ForegroundColor Green
  Write-Host '  TEST MODE COMPLETE! No physical drives were touched.          ' -ForegroundColor Green
  Write-Host '================================================================' -ForegroundColor Green
  Write-Host "  Test disk: $TestVdi" -ForegroundColor White
  Write-Host "  Log file : $LogFile" -ForegroundColor Gray

  if (-not $NoPause) {
    $bootVerify = (Read-Host '  Test-boot the installed .vdi in a fresh UEFI VM (no ISO)? [Y/n]').Trim()
  } else {
    $bootVerify = 'n'
  }
  if (($bootVerify -eq '' -or $bootVerify -match '^(y|yes)$') -and (Test-Path $TestVdi)) {
    $ErrorActionPreference = 'Continue'
    [void](Remove-VmSafely -name $VerifyName -dir $VerifyDir -DetachPort0)
    $verRes = Get-VmResources
    Write-Info "Allocating boot-verification VM: $($verRes.RamMB) MB RAM, $($verRes.Cpus) CPU(s), $($verRes.VramMB) MB VRAM."
    & $VbmPath createvm --name $VerifyName --ostype Linux_64 --register | Out-Null
    & $VbmPath modifyvm $VerifyName --firmware efi --memory $($verRes.RamMB) --cpus $($verRes.Cpus) --ioapic on `
      --graphicscontroller vmsvga --vram $($verRes.VramMB) --nic1 nat --audio-enabled off `
      --usb-xhci on --mouse usbtablet --boot1 disk --boot2 none --boot3 none --boot4 none | Out-Null
    & $VbmPath storagectl $VerifyName --name SATA --add sata --controller IntelAhci --portcount 1 --hostiocache on | Out-Null
    & $VbmPath storageattach $VerifyName --storagectl SATA --port 0 --device 0 --type hdd --medium $TestVdi | Out-Null
    & $VbmPath startvm $VerifyName --type gui | Out-Null
    if ($LASTEXITCODE -eq 0) {
      Write-Ok 'Boot-verification VM started with NO ISO attached!'
      Write-Info 'If Linux boots cleanly, your portable SSD build works. Close/power off that VM when done.'
      Start-Sleep -Seconds 5
      while ((Get-VmState $VerifyName) -notin @('poweroff', 'aborted', 'saved', 'unknown')) {
        Start-Sleep -Milliseconds 500
      }
      Start-Sleep -Seconds 2
    } else {
      Write-Warn 'Could not start boot-verification VM.'
    }
    [void](Remove-VmSafely -name $VerifyName -dir $VerifyDir -DetachPort0)
    $ErrorActionPreference = 'Stop'
  }

  if (-not $NoPause) {
    $del = (Read-Host '  Delete the test VDI file now? [y/N]').Trim()
    if ($del -match '^(y|yes)$') {
      $ErrorActionPreference = 'Continue'
      & $VbmPath closemedium disk $TestVdi --delete 2>$null | Out-Null
      $ErrorActionPreference = 'Stop'
      Remove-Item $TestVdi -Force -ErrorAction SilentlyContinue
      Write-Ok 'Test VDI deleted.'
    } else {
      Write-Ok "Kept $TestVdi for future boot checks."
    }
  } else {
    Write-Ok "Kept $TestVdi for GUI boot verification."
  }
} else {
  if ($useVdiFlash) {
    $flashTarget = Get-Disk -Number $verifyDisk.Number -ErrorAction Stop
    if ($flashTarget.IsBoot -or $flashTarget.IsSystem -or $flashTarget.FriendlyName -ne $verifyDisk.FriendlyName -or [int64]$flashTarget.Size -ne [int64]$verifyDisk.Size) {
      throw 'Target USB disk identity changed before flashing! Aborting for safety.'
    }
    Write-Info "Preparing Disk $($flashTarget.Number) ($($flashTarget.FriendlyName)) for direct sparse flash..."
    if ($flashTarget.IsOffline) { Set-Disk -Number $flashTarget.Number -IsOffline $false }
    if ($flashTarget.PartitionStyle -ne 'RAW') {
      Clear-Disk -Number $flashTarget.Number -RemoveData -RemoveOEM -Confirm:$false
    }
    & mountvol /N 2>$null | Out-Null
    $disabledAutomount = $true
    Write-Info 'Writing installed Linux system to USB flash drive (only allocated blocks are copied)...'
    Write-VdiToPhysicalDisk -vdiPath $FlashVdi -diskNumber $flashTarget.Number -diskSizeBytes $flashTarget.Size

    $ErrorActionPreference = 'Continue'
    & $VbmPath closemedium disk $FlashVdi --delete 2>$null | Out-Null
    $ErrorActionPreference = 'Stop'
    Remove-Item $FlashVdi -Force -ErrorAction SilentlyContinue
    Write-Ok 'Temporary staging VDI deleted.'

    & mountvol /E 2>$null | Out-Null
    $disabledAutomount = $false
    Write-Ok 'Re-enabled Windows automount (mountvol /E).'
    Update-Disk -Number $flashTarget.Number -ErrorAction SilentlyContinue
  }

  if ($disabledAutomount) {
    & mountvol /E 2>$null | Out-Null
    $disabledAutomount = $false
    Write-Ok 'Re-enabled Windows automount (mountvol /E).'
  }
  $finalDisk = Get-Disk -Number $verifyDisk.Number -ErrorAction SilentlyContinue
  if ($finalDisk -and $finalDisk.IsOffline) {
    Set-Disk -Number $finalDisk.Number -IsOffline $false
    $diskSetOffline = $false
    Write-Ok "Disk $($finalDisk.Number) is back online in Windows."
  }

  Write-Ok "Temporary helper files cleaned up. Log saved to: $LogFile"

  Write-Host ''
  Write-Host '  Final disk layout:' -ForegroundColor Cyan
  Get-Disk | Format-Table Number,FriendlyName,BusType,PartitionStyle,IsOffline,IsBoot,IsSystem,@{n='SizeGB';e={[math]::Round($_.Size/1GB,1)}} -AutoSize | Out-Host
  Get-Partition -DiskNumber $verifyDisk.Number -ErrorAction SilentlyContinue | Format-Table DiskNumber,PartitionNumber,Type,@{n='SizeGB';e={[math]::Round($_.Size/1GB,1)}} -AutoSize | Out-Host

  Write-Host '================================================================' -ForegroundColor Green
  Write-Host '  ALL DONE! Your portable UEFI Linux SSD is ready to boot.      ' -ForegroundColor Green
  Write-Host '================================================================' -ForegroundColor Green
  Write-Host '  Boot menu keys: F11 (MSI/ASRock) | F12 (Dell/Lenovo/Gigabyte) | F9 (HP) | F8 (ASUS)' -ForegroundColor White
  Write-Host '  If Windows asks to "format the disk", always click Cancel.' -ForegroundColor Gray
}
} finally {
  if ($disabledAutomount) {
    & mountvol /E 2>$null | Out-Null
    $disabledAutomount = $false
    Write-Ok 'Re-enabled Windows automount (mountvol /E).'
  }
  if ($diskSetOffline -and (-not $TestMode) -and $verifyDisk) {
    $restoreDisk = Get-Disk -Number $verifyDisk.Number -ErrorAction SilentlyContinue
    if ($restoreDisk -and $restoreDisk.IsOffline) {
      Set-Disk -Number $restoreDisk.Number -IsOffline $false -ErrorAction SilentlyContinue
    }
    $diskSetOffline = $false
  }
}
try { Stop-Transcript | Out-Null } catch {}
if (-not $NoPause) {
  Write-Host ''
  Read-Host 'Press Enter to close'
}
