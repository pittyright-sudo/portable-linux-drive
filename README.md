# Portable Linux SSD Builder (Auto Mode)

A distributable Windows tool that turns an external SSD or USB drive into a **plug-and-play portable Linux drive** — without touching your internal Windows drive.

## What Is Going to Happen?
1. **Pick your drive & Linux file** — Select your removable USB/SSD drive from the list, then pick your Linux `.iso` file in the file picker.
2. **One confirmation** — Type `ERASE` once to approve wiping that USB drive. Your main Windows drive is never touched or even visible to the installer.
3. **Automatic setup** — The tool installs **VirtualBox** (if not already installed) and prepares a temporary virtual PC. If Windows needs a one-time restart first, it restarts and picks back up automatically.
4. **Install Linux** — A window opens with the normal Linux installer. Click through it and simply **shut down the VM** when it finishes.
5. **Automatic portability fix (no terminal needed!)** — Right after the VM closes, a tiny headless Alpine rescue VM runs `portable-fix.sh -y` automatically (streaming live output in PowerShell), makes the drive boot on **any** PC, and powers itself off.
6. **Automatic cleanup** — The tool deletes the temporary VMs, brings your drive back online, and tells you it's done. After that, just plug the drive into any PC, tap the boot menu key (`F11`/`F12`/`F9`/`F8`), and pick it.

## What's Automated?
- **Explicit drive & ISO selection**: lists non-system drives (with `[USB]` drives sorted first, `[NOT-USB!]` / `[HAS WINDOWS!]` warnings, and serial number confirmation) and opens a Windows file picker for your `.iso` file.
- **Automatic SHA256 verification**: if a `.sha256`, `.sha256sum`, or `SHA256SUMS` file sits next to your ISO, it verifies the download before wiping anything.
- **Session logging**: saves a transcript to `%TEMP%\PortableLinuxBuilder\run.log` for easy troubleshooting.
- **One safety confirmation**: type `ERASE` once to approve wiping the target drive.
- **Auto-enables Windows Hypervisor Platform** if Hyper-V / Memory Integrity is active, **saves your selections**, and **auto-resumes after reboot** via `RunOnce`.
- **Auto-installs VirtualBox** via `winget` if it isn't installed.
- **Zero-terminal Phase 2 auto-fix**: after you shut down the installer VM, the tool downloads/caches **Alpine Linux `standard` (~380 MB)**, boots a **headless** rescue VM with a generated `localhost.apkovl.tar.gz` overlay, runs `portable-fix.sh -y` automatically, streams live output from COM1 to PowerShell, and powers itself off.
- **Zero-prompt fix + auto-shutdown**: `portable-fix.sh -y` applies all portability fixes with no prompts and powers off the VM automatically.
- **Auto-detects VM shutdown**, removes the temporary VM, deletes temp files, brings your SSD back online in Windows, and prints the final layout.

## How to Use
1. Plug in your external SSD/USB drive (20 GB+ recommended; **everything on it will be erased**).
2. Double-click **`Make-Portable-Linux.bat`** and approve the Administrator prompt.
3. Select your removable drive and `.iso` file, then confirm by typing **`ERASE`**.
4. *(If prompted for a one-time reboot, approve it — the tool automatically resumes after login.)*
5. When the VirtualBox window opens:
   - Run the normal Linux installer on `VBOX HARDDISK`, then **shut down the VM** when finished.
   - No terminal, no commands, no pasting — **Phase 2 runs automatically** in a headless Alpine rescue VM and streams progress right into PowerShell.
6. Once cleanup finishes, your portable SSD is brought back online in Windows and ready to boot! *(Note: if you encrypt your Linux root partition with LUKS, run `portable-fix.sh` interactively because headless mode cannot enter your passphrase.)*

## Booting Your Portable SSD
- Power on and tap your PC's boot menu key:
  - **F11**: MSI, ASRock
  - **F12**: Dell, Lenovo, Gigabyte
  - **F9**: HP
  - **F8**: ASUS
- Select your USB SSD.
- On some PCs you may need to disable **Secure Boot** in BIOS (or enroll keys with `sbctl`).
- On an **NVIDIA** PC using CachyOS, run `sudo chwd -a` once after first boot.
- Always click **Cancel** if Windows prompts to format the Linux partition.

## Testing Without a Real Drive
Double-click **`Test-Portable-Linux.bat`** (or run `.\Make-Portable-Linux.ps1 -TestMode` in PowerShell — it requests Administrator privileges automatically).

This creates a temporary dynamic 32 GB virtual disk (`%TEMP%\PortableLinuxBuilder\test-ssd.vdi`, expandable) instead of touching any physical drive. You can pass `-TestDiskSizeGB 40` to change its size. At the end, it offers to **test-boot the `.vdi` in a fresh UEFI VM with no ISO attached** to confirm the build actually boots, then lets you keep or delete the `.vdi`.

## Files in This Folder
- `Make-Portable-Linux.bat` — One-click elevated launcher
- `Test-Portable-Linux.bat` — One-click safe test launcher (uses a virtual `.vdi`, never touches real drives)
- `Make-Portable-Linux.ps1` — Automated orchestrator (explicit drive/ISO selection, auto-elevation, RunOnce resume, auto-cleanup, `-TestMode`)
- `portable-fix.sh` — Zero-prompt (`-y`) portability script (Arch/CachyOS, Debian/Ubuntu, Fedora)
- `README.md` — This guide
