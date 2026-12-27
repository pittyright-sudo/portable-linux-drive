# Portable Linux SSD Builder (Auto Mode)

A distributable Windows tool that turns an external SSD or USB drive into a **plug-and-play portable Linux drive** — without touching your internal Windows drive.

## What Is Going to Happen?
1. **Pick your drive & Linux file** — Select your removable USB/SSD drive from the list, then pick your Linux `.iso` file in the file picker.
2. **One confirmation** — Type `ERASE` once to approve wiping that USB drive. Your main Windows drive is never touched or even visible to the installer.
3. **Automatic setup** — The tool installs **VirtualBox** (if not already installed), sizes the VM to match your PC's available RAM and CPU cores, and prepares a temporary virtual PC. If Windows needs a one-time restart first, it restarts and picks back up automatically.
4. **Install Linux** — A window opens with the normal Linux installer. Click through it and simply **shut down the VM** when it finishes.
5. **Automatic portability fix (no terminal needed!)** — Right after the VM closes, a tiny headless Alpine rescue VM runs `portable-fix.sh -y` automatically (streaming live output in PowerShell), makes the drive boot on **any** PC, and powers itself off.
6. **Automatic cleanup** — The tool deletes the temporary VMs, brings your drive back online, and tells you it's done. After that, just plug the drive into any PC, tap the boot menu key (`F11`/`F12`/`F9`/`F8`), and pick it.

## What's Automated?
- **Explicit drive & ISO selection**: lists non-system drives (with `[USB]` drives sorted first, `[NOT-USB!]` / `[HAS WINDOWS!]` warnings, and serial number confirmation) and opens a Windows file picker for your `.iso` file.
- **Adaptive VM resources**: checks your PC's total RAM, currently free RAM, and CPU cores so it works smoothly on both 4–8 GB laptops and 32 GB+ desktops.
- **Removable USB flash drive support**: automatically pauses Windows automount (`mountvol /N` → guaranteed `mountvol /E` restore), mounts `/tmp` in RAM (`tmpfs`), and skips heavy extra driver downloads on slow thumb drives to prevent I/O errors.
- **Automatic SHA256 verification**: if a `.sha256`, `.sha256sum`, or `SHA256SUMS` file sits next to your ISO, it verifies the download before wiping anything.
- **Session logging**: saves a transcript to `%TEMP%\PortableLinuxBuilder\run.log` (and Phase 2 output to `portfix-serial.log`) for easy troubleshooting.
- **One safety confirmation**: type `ERASE` once to approve wiping the target drive.
- **Auto-enables Windows Hypervisor Platform** if Hyper-V / Memory Integrity is active, **saves your selections**, and **auto-resumes after reboot** via `RunOnce`.
- **Auto-installs VirtualBox** via `winget` if it isn't installed.
- **Zero-terminal Phase 2 auto-fix**: after you shut down the installer VM, the tool downloads/caches **Alpine Linux `standard` (~380 MB)**, boots a **headless** rescue VM with a generated `localhost.apkovl.tar.gz` overlay, runs `portable-fix.sh -y` automatically, streams live output from COM1 to PowerShell, and powers itself off.
- **Cross-distro portability**: supports Arch/CachyOS (`@`, `mkinitcpio`, `limine-mkinitcpio`, `systemd-boot`), Fedora/Nobara (`root` + separate `/boot`, `dracut`, `GRUB2`), and Ubuntu/Debian (`@rootfs`, `update-initramfs`, `GRUB`).
- **Auto-detects VM shutdown**, removes the temporary VMs safely, cleans up temp files, brings your SSD back online in Windows, and prints the final layout.

## What You Need
- A **Windows 10 or 11** PC with an internet connection
- An **external USB SSD** or fast USB drive (**32 GB or larger**; a USB SSD is strongly recommended over a thumb drive for speed and reliability)
  > [!CAUTION]
  > **Everything currently on the USB drive you pick will be permanently erased.** Back up anything important first.
- A Linux installer file ending in **`.iso`** (for example: [Ubuntu](https://ubuntu.com/download/desktop), [Linux Mint](https://linuxmint.com/download.php), [CachyOS](https://cachyos.org/download/), or [Nobara](https://nobaraproject.org/download-nobara/))

---

## Step-by-Step Guide

1. **Download this folder** (click **Code → Download ZIP**, then right-click the ZIP → **Extract All**).
2. **Plug in your USB drive.**
3. **Start the tool:** Double-click **`Make-Portable-Linux.bat`** and click **Yes** when Windows asks for Administrator permission.
4. **Pick your USB drive:** Type the number next to your USB drive and press **Enter**.
5. **Pick your Linux file:** Select the `.iso` file you downloaded in the file window and click **Open**.
6. **Confirm:** Double-check that the right USB drive is shown, type **`ERASE`** (all caps), and press **Enter**.
   - *If your PC needs a built-in Windows feature enabled, the tool will ask to restart once. Approve it — it automatically reopens and continues after you log back in.*
7. **Wait for setup:** The tool automatically installs VirtualBox (if you don't already have it) and opens a new window running Linux.
8. **Install Linux in the new window:**
   - Click the **Install** button on the Linux screen.
   - Follow the normal prompts (language, timezone, your name, and password).
   - When asked where to install, choose **Erase disk**. Only one disk is shown (`VBOX HARDDISK`) — that's your USB drive.
   - *Tip: Keep the default filesystem (`btrfs` or `ext4`) and leave **LVM** and **Encryption** off so the automatic finish works smoothly.*
   - When installation finishes, **uncheck "Restart now"** and **shut down** that Linux window (Power menu → **Shut Down**).
9. **Wait 1–2 minutes:** Leave the PowerShell window open! Once the Linux window closes, the tool automatically makes the drive bootable on any PC, cleans everything up, and prints **`ALL DONE!`**.

> [!IMPORTANT]
> If Windows ever pops up a message saying *"You need to format the disk before you can use it"*, **always click Cancel.** Windows simply can't read Linux files—your drive is fine.

---

## How to Boot Into Your Portable Linux Drive

1. Plug the USB drive into any computer (use a fast **USB 3** port — usually blue, red, or USB-C).
2. Turn on or restart the computer, and **repeatedly tap the Boot Menu key** right as the screen turns on:

| PC / Motherboard Brand | Boot Menu Key |
| :--- | :---: |
| Dell, Lenovo, Gigabyte | **F12** |
| MSI, ASRock | **F11** |
| HP | **F9** |
| ASUS | **F8** |

3. Pick your USB drive from the list and press **Enter** — Linux starts right up!
4. **Want Windows back?** Just restart normally without tapping the boot key (or unplug the USB drive).

> [!TIP]
> - Always **Shut Down** Linux properly before unplugging the USB drive.
> - If a computer refuses to boot from the USB drive, open that PC's BIOS settings and disable **Secure Boot**.

---

## Useful Options & Testing
- **Test safely without a real drive:** Double-click **`Test-Portable-Linux.bat`** (uses a temporary virtual `.vdi` disk and offers to test-boot it in a fresh UEFI VM with no ISO attached).
- **Re-run just the Phase 2 portability fix (no reinstall):** `.\Make-Portable-Linux.ps1 -FixOnly`
- **Skip extra driver downloads (faster on slow USB drives):** `.\Make-Portable-Linux.ps1 -SkipDrivers` *(auto-enabled for removable USB flash drives)*

## Files in This Folder
- `Make-Portable-Linux.bat` — One-click elevated launcher
- `Make-Portable-Linux.ps1` — Automated orchestrator v1.5 (explicit drive/ISO selection, adaptive VM resources, auto-elevation, RunOnce resume, headless Phase 2, `-TestMode`, `-FixOnly`, `-SkipDrivers`)
- `portable-fix.sh` — Zero-prompt (`-y`) portability script (Arch/CachyOS, Debian/Ubuntu, Fedora/Nobara)
- `Test-Portable-Linux.bat` — One-click safe test launcher (`-TestMode`)
- `CHANGELOG.md` — Version history
- `LICENSE` — MIT License
- `README.md` — This guide

<img width="1642" height="991" alt="image" src="https://github.com/user-attachments/assets/24f45820-e1ff-47d9-8b11-73ab481f9a7a" />
<img width="1040" height="607" alt="image" src="https://github.com/user-attachments/assets/96f85a22-9d75-49d2-803d-23f8e7677627" />
