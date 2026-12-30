#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::io::{BufReader, Read};
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};
use tauri::{AppHandle, Emitter, Manager};
use tokio::io::{AsyncBufReadExt, BufReader as TokioBufReader};
use tokio::process::Command as TokioCommand;

const CREATE_NO_WINDOW: u32 = 0x08000000;
const REPO_OWNER: &str = "pittyright-sudo";
const REPO_NAME: &str = "portable-linux-drive";
const APP_VERSION: &str = env!("CARGO_PKG_VERSION");

const EMBEDDED_PS1: &str = include_str!("../../../Make-Portable-Linux.ps1");
const EMBEDDED_FIX_SH: &str = include_str!("../../../portable-fix.sh");

static BUILD_RUNNING: AtomicBool = AtomicBool::new(false);

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct AppInfo {
    version: String,
    repo_url: String,
}

#[derive(Serialize, Deserialize, Debug, Clone)]
#[serde(rename_all = "camelCase")]
struct DriveInfo {
    number: i32,
    friendly_name: String,
    bus_type: String,
    size_gb: f64,
    serial_number: String,
    volumes: String,
    is_usb: bool,
    is_removable: bool,
    has_windows: bool,
    partition_style: String,
}

#[derive(Serialize, Deserialize, Debug)]
#[serde(rename_all = "camelCase")]
struct HostResources {
    total_gb: f64,
    free_gb: f64,
    logical_cpus: u32,
    vm_ram_mb: u32,
    vm_cpus: u32,
    vm_vram_mb: u32,
    fix_ram_mb: u32,
    fix_cpus: u32,
    low_ram: bool,
    bitlocker_on: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct IsoInfo {
    path: String,
    file_name: String,
    size_gb: f64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ChecksumResult {
    status: String, // "verified" | "mismatch" | "none" | "error"
    expected: Option<String>,
    actual: Option<String>,
    sum_file: Option<String>,
    message: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct BuildConfig {
    mode: String, // "full" | "fixOnly" | "testMode"
    disk_number: Option<i32>,
    iso_path: Option<String>,
    skip_drivers: bool,
    test_disk_size_gb: Option<u32>,
}

#[derive(Serialize, Clone)]
#[serde(rename_all = "camelCase")]
struct LogEvent {
    line: String,
    level: String,
}

#[derive(Serialize, Clone)]
#[serde(rename_all = "camelCase")]
struct StepEvent {
    step: u32,
    total: u32,
    label: String,
}

#[derive(Serialize, Clone)]
#[serde(rename_all = "camelCase")]
struct DoneEvent {
    success: bool,
    exit_code: i32,
    log_path: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct UpdateCheckResult {
    update_available: bool,
    current_version: String,
    latest_version: String,
    tag_name: String,
    release_name: String,
    notes: String,
    asset_name: Option<String>,
    download_url: Option<String>,
    release_url: String,
}

#[derive(Deserialize)]
struct GhAsset {
    name: String,
    browser_download_url: String,
}

#[derive(Deserialize)]
struct GhRelease {
    tag_name: String,
    name: Option<String>,
    body: Option<String>,
    html_url: String,
    assets: Option<Vec<GhAsset>>,
}

fn work_dir() -> PathBuf {
    std::env::temp_dir().join("PortableLinuxBuilder")
}

fn extract_engine_scripts() -> Result<PathBuf, String> {
    let dir = work_dir().join("engine");
    fs::create_dir_all(&dir).map_err(|e| format!("Failed creating engine dir: {e}"))?;
    let ps1_path = dir.join("Make-Portable-Linux.ps1");
    let sh_path = dir.join("portable-fix.sh");
    fs::write(&ps1_path, EMBEDDED_PS1).map_err(|e| format!("Failed writing engine ps1: {e}"))?;
    let sh_lf = EMBEDDED_FIX_SH.replace("\r\n", "\n");
    fs::write(&sh_path, sh_lf).map_err(|e| format!("Failed writing portable-fix.sh: {e}"))?;
    Ok(ps1_path)
}

fn run_ps_hidden(script: &str) -> Result<String, String> {
    let out = std::process::Command::new("powershell.exe")
        .args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", script])
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .map_err(|e| format!("Failed launching PowerShell: {e}"))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Err(if err.is_empty() {
            format!("PowerShell exited with {}", out.status)
        } else {
            err
        });
    }
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
}

fn parse_semver_tuple(s: &str) -> Option<(u32, u32, u32)> {
    let trimmed = s.trim().trim_start_matches(|c: char| !c.is_ascii_digit());
    if trimmed.is_empty() {
        return None;
    }
    let clean = trimmed.split(|c: char| c == '-' || c == '+').next()?;
    let parts: Vec<&str> = clean.split('.').collect();
    let major = parts.first()?.parse::<u32>().ok()?;
    let minor = parts.get(1).and_then(|v| v.parse::<u32>().ok()).unwrap_or(0);
    let patch = parts.get(2).and_then(|v| v.parse::<u32>().ok()).unwrap_or(0);
    Some((major, minor, patch))
}

#[tauri::command]
fn get_app_info() -> AppInfo {
    AppInfo {
        version: APP_VERSION.to_string(),
        repo_url: format!("https://github.com/{REPO_OWNER}/{REPO_NAME}"),
    }
}

#[tauri::command]
async fn list_drives() -> Result<Vec<DriveInfo>, String> {
    tokio::task::spawn_blocking(|| {
        let ps = r#"
$disks = @(Get-Disk | Where-Object { -not $_.IsBoot -and -not $_.IsSystem -and $_.OperationalStatus -ne 'Lost Communication' } | Sort-Object @{Expression={$_.BusType -ne 'USB'}}, Number)
$res = @()
foreach ($d in $disks) {
  $vols = @(Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue | Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter -or $_.FileSystemLabel })
  $volInfo = ($vols | ForEach-Object {
    $lbl = if ($_.FileSystemLabel) { $_.FileSystemLabel } else { 'No Label' }
    $dl  = if ($_.DriveLetter) { "$($_.DriveLetter):" } else { 'no-letter' }
    "$dl ($lbl)"
  }) -join ', '
  if (-not $volInfo) { $volInfo = [string]$d.PartitionStyle }
  $hasWin = $false
  foreach ($v in $vols) {
    if ($v.DriveLetter -and (Test-Path "$($v.DriveLetter):\Windows\System32")) { $hasWin = $true }
  }
  $isRem = $false
  try {
    $dd = Get-CimInstance Win32_DiskDrive -Filter "Index=$($d.Number)" -ErrorAction SilentlyContinue
    if ($dd -and $dd.MediaType -match 'Removable') { $isRem = $true }
  } catch {}
  $res += [pscustomobject]@{
    number         = [int]$d.Number
    friendlyName   = [string]$d.FriendlyName
    busType        = [string]$d.BusType
    sizeGb         = [math]::Round($d.Size / 1GB, 1)
    serialNumber   = if ($d.SerialNumber) { $d.SerialNumber.Trim() } else { 'N/A' }
    volumes        = $volInfo
    isUsb          = ($d.BusType -eq 'USB')
    isRemovable    = $isRem
    hasWindows     = $hasWin
    partitionStyle = [string]$d.PartitionStyle
  }
}
if ($res.Count -eq 0) { '[]' } else { ConvertTo-Json -InputObject @($res) -Compress }
"#;
        let out = run_ps_hidden(ps)?;
        if out.is_empty() {
            return Ok(vec![]);
        }
        serde_json::from_str::<Vec<DriveInfo>>(&out)
            .map_err(|e| format!("Failed parsing drive list: {e} (raw: {out})"))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn get_host_resources() -> Result<HostResources, String> {
    tokio::task::spawn_blocking(|| {
        let ps = r#"
$cs = Get-CimInstance Win32_ComputerSystem
$os = Get-CimInstance Win32_OperatingSystem
$logical = [int]$env:NUMBER_OF_PROCESSORS
$totalMB = [int][math]::Floor($cs.TotalPhysicalMemory / 1MB)
$freeMB  = [int][math]::Floor($os.FreePhysicalMemory / 1KB)
$r256 = { param($v) [int]([math]::Floor($v / 256) * 256) }
$rawRam = [math]::Min(8192, [math]::Min([math]::Floor($totalMB * 0.50), [math]::Floor($freeMB * 0.75)))
$ramMB = [math]::Max(2048, (& $r256 $rawRam))
if ($totalMB -le 4096) { $ramMB = [math]::Min($ramMB, 2048) }
$cpus = if ($logical -le 2) { 1 } else { [math]::Min(6, [math]::Max(2, [int][math]::Floor($logical / 2))) }
$vram = if ($totalMB -ge 7168) { 128 } else { 64 }
$rawFix = [math]::Min(3072, [math]::Floor($freeMB * 0.50))
$fixRam = [math]::Max(1024, (& $r256 $rawFix))
$fixCpus = [math]::Min(2, $cpus)
$bl = $false
try {
  $v = (New-Object -ComObject Shell.Application).NameSpace('C:').Self.ExtendedProperty('System.Volume.BitLockerProtection')
  if ($v -eq 1) { $bl = $true }
} catch {}
[pscustomobject]@{
  totalGb     = [math]::Round($totalMB / 1024, 1)
  freeGb      = [math]::Round($freeMB / 1024, 1)
  logicalCpus = $logical
  vmRamMb     = $ramMB
  vmCpus      = $cpus
  vmVramMb    = $vram
  fixRamMb    = $fixRam
  fixCpus     = $fixCpus
  lowRam      = ($freeMB -lt 2560)
  bitlockerOn = $bl
} | ConvertTo-Json -Compress
"#;
        let out = run_ps_hidden(ps)?;
        serde_json::from_str::<HostResources>(&out)
            .map_err(|e| format!("Failed parsing host resources: {e}"))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn pick_iso_file() -> Result<Option<IsoInfo>, String> {
    tokio::task::spawn_blocking(|| {
        let mut dialog = rfd::FileDialog::new()
            .set_title("Select Linux ISO Image")
            .add_filter("ISO Images", &["iso"]);
        if let Ok(profile) = std::env::var("USERPROFILE") {
            let dl = PathBuf::from(profile).join("Downloads");
            if dl.exists() {
                dialog = dialog.set_directory(dl);
            }
        }
        let picked = dialog.pick_file();
        match picked {
            Some(path) => {
                let meta = fs::metadata(&path).map_err(|e| e.to_string())?;
                let file_name = path
                    .file_name()
                    .map(|s| s.to_string_lossy().to_string())
                    .unwrap_or_default();
                let size_gb = ((meta.len() as f64) / 1_073_741_824.0 * 100.0).round() / 100.0;
                Ok(Some(IsoInfo {
                    path: path.to_string_lossy().to_string(),
                    file_name,
                    size_gb,
                }))
            }
            None => Ok(None),
        }
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn verify_iso_checksum(iso_path: String) -> Result<ChecksumResult, String> {
    tokio::task::spawn_blocking(move || {
        let iso = PathBuf::from(&iso_path);
        if !iso.exists() {
            return Ok(ChecksumResult {
                status: "error".into(),
                expected: None,
                actual: None,
                sum_file: None,
                message: "ISO file not found.".into(),
            });
        }
        let dir = iso.parent().unwrap_or_else(|| Path::new("."));
        let leaf = iso
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_default();

        let candidates = [
            PathBuf::from(format!("{iso_path}.sha256")),
            PathBuf::from(format!("{iso_path}.sha256sum")),
            dir.join("SHA256SUMS"),
            dir.join("sha256sums.txt"),
        ];

        let sum_path = candidates.into_iter().find(|p| p.exists());
        let Some(sum_path) = sum_path else {
            return Ok(ChecksumResult {
                status: "none".into(),
                expected: None,
                actual: None,
                sum_file: None,
                message: "No .sha256 / SHA256SUMS file found next to ISO.".into(),
            });
        };

        let sum_name = sum_path
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_default();
        let content = fs::read_to_string(&sum_path).unwrap_or_default();
        let mut expected: Option<String> = None;

        for line in content.lines() {
            let t = line.trim();
            if t.len() == 64 && t.chars().all(|c| c.is_ascii_hexdigit()) {
                expected = Some(t.to_ascii_lowercase());
                break;
            }
            let mut parts = t.splitn(2, char::is_whitespace);
            if let (Some(hash), Some(rest)) = (parts.next(), parts.next()) {
                if hash.len() == 64 && hash.chars().all(|c| c.is_ascii_hexdigit()) {
                    let fname = rest.trim().trim_start_matches('*');
                    let fname_leaf = Path::new(fname)
                        .file_name()
                        .map(|s| s.to_string_lossy().to_string())
                        .unwrap_or_default();
                    if fname_leaf == leaf || sum_name.starts_with(&leaf) {
                        expected = Some(hash.to_ascii_lowercase());
                        break;
                    }
                }
            }
        }

        let Some(exp) = expected else {
            return Ok(ChecksumResult {
                status: "none".into(),
                expected: None,
                actual: None,
                sum_file: Some(sum_name.clone()),
                message: format!("Found {sum_name}, but no matching hash entry for {leaf}."),
            });
        };

        let file = File::open(&iso).map_err(|e| format!("Failed reading ISO: {e}"))?;
        let mut reader = BufReader::with_capacity(4 * 1024 * 1024, file);
        let mut hasher = Sha256::new();
        let mut buf = vec![0u8; 4 * 1024 * 1024];
        loop {
            let n = reader.read(&mut buf).map_err(|e| e.to_string())?;
            if n == 0 {
                break;
            }
            hasher.update(&buf[..n]);
        }
        let digest = hasher.finalize();
        let actual: String = digest.iter().map(|b| format!("{b:02x}")).collect();

        if actual == exp {
            Ok(ChecksumResult {
                status: "verified".into(),
                expected: Some(exp),
                actual: Some(actual.clone()),
                sum_file: Some(sum_name),
                message: format!("SHA256 verified ({}…)", &actual[..12]),
            })
        } else {
            Ok(ChecksumResult {
                status: "mismatch".into(),
                expected: Some(exp),
                actual: Some(actual),
                sum_file: Some(sum_name),
                message: "SHA256 MISMATCH! The ISO may be corrupted or incomplete.".into(),
            })
        }
    })
    .await
    .map_err(|e| e.to_string())?
}

fn classify_line(line: &str) -> &'static str {
    let t = line.trim();
    if t.starts_with('[') && t.contains("/8]") {
        "step"
    } else if t.contains("[OK]") || t.contains("PORTFIX_DONE") || t.contains("ALL DONE") {
        "ok"
    } else if t.contains("[!]") || t.contains("WARNING") {
        "warn"
    } else if t.contains("ERROR") || t.contains("PORTFIX_FAIL") || t.contains("Exception") {
        "err"
    } else {
        "info"
    }
}

fn parse_step_header(line: &str) -> Option<(u32, u32, String)> {
    let t = line.trim();
    if !t.starts_with('[') {
        return None;
    }
    let close = t.find(']')?;
    let inside = &t[1..close];
    let (a, b) = inside.split_once('/')?;
    let step = a.parse::<u32>().ok()?;
    let total = b.parse::<u32>().ok()?;
    let label = t[close + 1..].trim().to_string();
    Some((step, total, label))
}

#[tauri::command]
async fn start_build(app: AppHandle, config: BuildConfig) -> Result<(), String> {
    if BUILD_RUNNING
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return Err("A build is already running.".into());
    }

    let ps1_path = match extract_engine_scripts() {
        Ok(p) => p,
        Err(e) => {
            BUILD_RUNNING.store(false, Ordering::SeqCst);
            return Err(e);
        }
    };

    let mut args: Vec<String> = vec![
        "-NoProfile".into(),
        "-ExecutionPolicy".into(),
        "Bypass".into(),
        "-File".into(),
        ps1_path.to_string_lossy().to_string(),
        "-AutoConfirm".into(),
        "-NoPause".into(),
    ];

    match config.mode.as_str() {
        "testMode" => {
            args.push("-TestMode".into());
            if let Some(sz) = config.test_disk_size_gb {
                args.push("-TestDiskSizeGB".into());
                args.push(sz.to_string());
            }
            if let Some(iso) = config.iso_path {
                args.push("-IsoFile".into());
                args.push(iso);
            }
        }
        "fixOnly" => {
            args.push("-FixOnly".into());
            if let Some(d) = config.disk_number {
                args.push("-DiskNumber".into());
                args.push(d.to_string());
            }
        }
        _ => {
            if let Some(d) = config.disk_number {
                args.push("-DiskNumber".into());
                args.push(d.to_string());
            }
            if let Some(iso) = config.iso_path {
                args.push("-IsoFile".into());
                args.push(iso);
            }
        }
    }

    if config.skip_drivers {
        args.push("-SkipDrivers".into());
    }

    let mut child = TokioCommand::new("powershell.exe")
        .args(&args)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .creation_flags(CREATE_NO_WINDOW)
        .spawn()
        .map_err(|e| {
            BUILD_RUNNING.store(false, Ordering::SeqCst);
            format!("Failed to start engine: {e}")
        })?;

    let stdout = child.stdout.take();
    let stderr = child.stderr.take();
    let app_out = app.clone();
    let app_err = app.clone();

    tokio::spawn(async move {
        let out_task = tokio::spawn(async move {
            if let Some(out) = stdout {
                let mut lines = TokioBufReader::new(out).lines();
                while let Ok(Some(line)) = lines.next_line().await {
                    if let Some((step, total, label)) = parse_step_header(&line) {
                        let _ = app_out.emit("build-step", StepEvent { step, total, label });
                    }
                    let level = classify_line(&line).to_string();
                    let _ = app_out.emit("build-log", LogEvent { line, level });
                }
            }
        });

        let err_task = tokio::spawn(async move {
            if let Some(err) = stderr {
                let mut lines = TokioBufReader::new(err).lines();
                while let Ok(Some(line)) = lines.next_line().await {
                    let t = line.trim();
                    // VBoxManage writes benign 0%..100% progress to stderr; don't color it red
                    let level = if (t.starts_with("0%...") || t.contains("...100%"))
                        && !t.to_ascii_lowercase().contains("error")
                    {
                        "info"
                    } else {
                        "err"
                    };
                    let _ = app_err.emit(
                        "build-log",
                        LogEvent {
                            line,
                            level: level.into(),
                        },
                    );
                }
            }
        });

        let status = child.wait().await;
        let _ = out_task.await;
        let _ = err_task.await;
        BUILD_RUNNING.store(false, Ordering::SeqCst);

        let code = status.ok().and_then(|s| s.code()).unwrap_or(-1);
        let log_path = work_dir().join("run.log").to_string_lossy().to_string();
        let _ = app.emit(
            "build-done",
            DoneEvent {
                success: code == 0,
                exit_code: code,
                log_path,
            },
        );
    });

    Ok(())
}

#[tauri::command]
fn open_log_folder() -> Result<(), String> {
    let dir = work_dir();
    fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    std::process::Command::new("explorer.exe")
        .arg(dir)
        .spawn()
        .map_err(|e| e.to_string())?;
    Ok(())
}

#[tauri::command]
async fn focus_vbox_window() -> Result<String, String> {
    tokio::task::spawn_blocking(|| {
        let ps = r#"
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class WinFocus {
  [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
}
'@
$p = Get-Process VirtualBoxVM -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
if (-not $p) { throw 'VirtualBox VM window is not open yet — give it a few seconds.' }
[WinFocus]::ShowWindowAsync($p.MainWindowHandle, 9) | Out-Null
[WinFocus]::SetForegroundWindow($p.MainWindowHandle) | Out-Null
'Brought VirtualBox window to front.'
"#;
        run_ps_hidden(ps)
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn launch_test_boot_vm() -> Result<String, String> {
    tokio::task::spawn_blocking(|| {
        let ps = r#"
$vbm = 'C:\Program Files\Oracle\VirtualBox\VBoxManage.exe'
$vdi = Join-Path $env:TEMP 'PortableLinuxBuilder\test-ssd.vdi'
if (-not (Test-Path $vdi)) { throw "Test VDI not found at $vdi" }
$name = 'PortableLinux-Verify'
$dir  = Join-Path $env:USERPROFILE "VirtualBox VMs\$name"
$ErrorActionPreference = 'Continue'
if ((& $vbm list runningvms) -match "`"$name`"") { & $vbm controlvm $name poweroff 2>$null | Out-Null; Start-Sleep -Seconds 2 }
if ((& $vbm list vms) -match "`"$name`"") {
  & $vbm storageattach $name --storagectl SATA --port 0 --device 0 --medium none 2>$null | Out-Null
  & $vbm unregistervm $name --delete 2>$null | Out-Null
}
if (Test-Path $dir) { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue }
& $vbm createvm --name $name --ostype Linux_64 --register | Out-Null
& $vbm modifyvm $name --firmware efi --memory 4096 --cpus 2 --ioapic on --graphicscontroller vmsvga --vram 128 --nic1 nat --audio-enabled off --usb-xhci on --mouse usbtablet --boot1 disk --boot2 none --boot3 none --boot4 none | Out-Null
& $vbm storagectl $name --name SATA --add sata --controller IntelAhci --portcount 1 --hostiocache on | Out-Null
& $vbm storageattach $name --storagectl SATA --port 0 --device 0 --type hdd --medium $vdi | Out-Null
& $vbm startvm $name --type gui | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Failed to start boot-verification VM.' }
'Started boot-verification VM (no ISO attached).'
"#;
        run_ps_hidden(ps)
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn delete_test_vdi() -> Result<String, String> {
    tokio::task::spawn_blocking(|| {
        let ps = r#"
$vbm = 'C:\Program Files\Oracle\VirtualBox\VBoxManage.exe'
$vdi = Join-Path $env:TEMP 'PortableLinuxBuilder\test-ssd.vdi'
$name = 'PortableLinux-Verify'
$ErrorActionPreference = 'Continue'
if ((& $vbm list runningvms) -match "`"$name`"") { & $vbm controlvm $name poweroff 2>$null | Out-Null; Start-Sleep -Seconds 2 }
if ((& $vbm list vms) -match "`"$name`"") {
  & $vbm storageattach $name --storagectl SATA --port 0 --device 0 --medium none 2>$null | Out-Null
  & $vbm unregistervm $name --delete 2>$null | Out-Null
}
& $vbm closemedium disk $vdi --delete 2>$null | Out-Null
Remove-Item $vdi -Force -ErrorAction SilentlyContinue
'Deleted test-ssd.vdi.'
"#;
        run_ps_hidden(ps)
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn check_for_update() -> Result<UpdateCheckResult, String> {
    let url = format!("https://api.github.com/repos/{REPO_OWNER}/{REPO_NAME}/releases/latest");
    let client = reqwest::Client::builder()
        .user_agent(format!("PortableLinuxBuilder/{APP_VERSION}"))
        .timeout(std::time::Duration::from_secs(12))
        .build()
        .map_err(|e| e.to_string())?;

    let resp = client
        .get(&url)
        .send()
        .await
        .map_err(|e| format!("Network error checking updates: {e}"))?;

    if !resp.status().is_success() {
        return Err(format!("GitHub API returned HTTP {}", resp.status()));
    }

    let rel: GhRelease = resp
        .json()
        .await
        .map_err(|e| format!("Failed parsing GitHub release JSON: {e}"))?;

    let cur_tuple = parse_semver_tuple(APP_VERSION).unwrap_or((2, 0, 0));
    let lat_tuple = parse_semver_tuple(&rel.tag_name).unwrap_or((0, 0, 0));
    let update_available = lat_tuple > cur_tuple;

    let assets = rel.assets.unwrap_or_default();
    let best_asset = assets
        .iter()
        .find(|a| a.name.to_ascii_lowercase().ends_with(".exe"))
        .or_else(|| {
            assets
                .iter()
                .find(|a| a.name.to_ascii_lowercase().ends_with(".zip"))
        });

    Ok(UpdateCheckResult {
        update_available,
        current_version: APP_VERSION.to_string(),
        latest_version: format!("{}.{}.{}", lat_tuple.0, lat_tuple.1, lat_tuple.2),
        tag_name: rel.tag_name,
        release_name: rel.name.unwrap_or_default(),
        notes: rel.body.unwrap_or_default(),
        asset_name: best_asset.map(|a| a.name.clone()),
        download_url: best_asset.map(|a| a.browser_download_url.clone()),
        release_url: rel.html_url,
    })
}

#[tauri::command]
async fn install_update(
    app: AppHandle,
    download_url: Option<String>,
    asset_name: Option<String>,
    release_url: String,
) -> Result<String, String> {
    let Some(dl_url) = download_url else {
        let _ = std::process::Command::new("cmd")
            .args(["/c", "start", "", &release_url])
            .creation_flags(CREATE_NO_WINDOW)
            .spawn();
        return Ok("Opened latest release page in your browser.".into());
    };

    let name = asset_name.unwrap_or_else(|| "PortableLinuxBuilder-update.exe".into());
    if !name.to_ascii_lowercase().ends_with(".exe") {
        let _ = std::process::Command::new("cmd")
            .args(["/c", "start", "", &release_url])
            .creation_flags(CREATE_NO_WINDOW)
            .spawn();
        return Ok("Opened latest release page to download the update archive.".into());
    }

    let update_dir = work_dir().join("update");
    fs::create_dir_all(&update_dir).map_err(|e| e.to_string())?;
    let target_file = update_dir.join(&name);

    let client = reqwest::Client::builder()
        .user_agent(format!("PortableLinuxBuilder/{APP_VERSION}"))
        .timeout(std::time::Duration::from_secs(180))
        .build()
        .map_err(|e| e.to_string())?;

    let bytes = client
        .get(&dl_url)
        .send()
        .await
        .map_err(|e| format!("Download failed: {e}"))?
        .error_for_status()
        .map_err(|e| format!("Download HTTP error: {e}"))?
        .bytes()
        .await
        .map_err(|e| format!("Failed reading update bytes: {e}"))?;

    fs::write(&target_file, &bytes).map_err(|e| format!("Failed saving update: {e}"))?;

    let lower = name.to_ascii_lowercase();
    let is_installer = lower.contains("setup") || lower.contains("installer");

    if is_installer {
        std::process::Command::new(&target_file)
            .spawn()
            .map_err(|e| format!("Failed launching installer: {e}"))?;
        app.exit(0);
        return Ok("Launching update installer...".into());
    }

    // Portable single-EXE self-replace after current process exits
    let current_exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let pid = std::process::id();
    let helper = update_dir.join("apply-update.ps1");
    let helper_script = format!(
        r#"
$pidToWait = {pid}
while (Get-Process -Id $pidToWait -ErrorAction SilentlyContinue) {{ Start-Sleep -Milliseconds 300 }}
Start-Sleep -Milliseconds 400
Copy-Item -Path '{src}' -Destination '{dst}' -Force
Start-Process -FilePath '{dst}'
"#,
        src = target_file.to_string_lossy().replace('\'', "''"),
        dst = current_exe.to_string_lossy().replace('\'', "''"),
    );
    fs::write(&helper, helper_script).map_err(|e| e.to_string())?;

    std::process::Command::new("powershell.exe")
        .args([
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            &helper.to_string_lossy(),
        ])
        .creation_flags(CREATE_NO_WINDOW)
        .spawn()
        .map_err(|e| format!("Failed launching updater helper: {e}"))?;

    app.exit(0);
    Ok("Applying update and restarting...".into())
}

fn main() {
    tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![
            get_app_info,
            list_drives,
            get_host_resources,
            pick_iso_file,
            verify_iso_checksum,
            start_build,
            open_log_folder,
            focus_vbox_window,
            launch_test_boot_vm,
            delete_test_vdi,
            check_for_update,
            install_update,
        ])
        .setup(|app| {
            let _ = app.get_webview_window("main");
            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("error while running Portable Linux Builder");
}
