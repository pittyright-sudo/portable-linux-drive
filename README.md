# Portable Linux Builder

A standalone Windows desktop app (`.exe`) that turns an external SSD or USB drive into a **plug-and-play portable Linux drive** — without touching your internal Windows drive.

> [!NOTE]
> Your main Windows drive is hidden from the app and never attached to the installer VM, so you cannot accidentally erase Windows.

## Download
Grab the latest standalone **`PortableLinuxBuilder-v2.0.4.exe`** from [**Releases**](https://github.com/pittyright-sudo/portable-linux-drive/releases/latest) — just double-click to run (no installation or extra files needed).

## What Is Going to Happen?
1. **Pick your drive & Linux file** — Select your removable USB/SSD drive from the dropdown, then click **Browse** to pick your Linux `.iso` file (automatic SHA256 verification included).
2. **One confirmation** — Type `ERASE` once in the confirmation popup to approve wiping that USB drive. Your main Windows drive is never touched.
3. **Automatic setup** — The app installs **VirtualBox** (if not already installed), sizes the VM to match your PC's available RAM and CPU cores, and prepares a temporary virtual PC. If Windows needs a one-time restart for Hypervisor Platform, it restarts and picks back up automatically.
4. **Install Linux** — A VirtualBox window opens with the normal Linux installer. Click through it, **uncheck "Restart now"**, and **shut down the VM** when it finishes.
5. **Automatic portability fix (no terminal needed!)** — Right after the VM closes, a tiny headless Alpine rescue VM runs `portable-fix.sh -y` automatically (streaming live output in the app), makes the drive boot on **any** PC, and powers itself off.
6. **Automatic cleanup** — The app deletes the temporary VMs, brings your drive back online, and tells you it's done. After that, just plug the drive into any PC, tap the boot menu key (`F11`/`F12`/`F9`/`F8`), and pick it.

## Highlights
- **Standalone Windows `.exe` (Tauri v2, ~4.5 MB):** Embedded UAC Administrator manifest and embedded scripts — zero extra downloads or `.bat` wrappers.
- **In-app Updater:** Checks GitHub Releases automatically (`Check for updates` turns green **`New Update!`** when a newer release is available and updates in place).
- **3 Built-in Modes:** **Full Build**, **Fix-Only (Phase 2)** (re-run the portability fix without reinstalling), and **Safe Test Mode** (uses a temporary virtual `.vdi` + one-click **Test-Boot in UEFI VM**).
- **Wrong-drive guardrails:** Lists non-system drives with `[USB SSD]`, `[USB Flash]`, `[NOT USB!]`, and `[HAS WINDOWS!]` badges plus serial number confirmation.
- **Adaptive VM resources:** Checks your PC's total RAM, currently free RAM, and CPU cores so it works smoothly on both 4–8 GB laptops and 32 GB+ desktops.
- **Removable USB flash drive support:** Automatically installs removable USB thumb drives to a fast local virtual disk (`.vdi`), runs Phase 2 on the `.vdi`, and then **sparse-flashes allocated blocks directly to the USB drive** with live `%`, `MB/s`, and ETA — eliminating Fedora/Ubuntu/CachyOS installer write and USB passthrough errors (fixed USB SSDs still use direct RawDisk VMDK at full SSD speed). Also mounts `/tmp` in RAM (`tmpfs`) and auto-enables `--skip-drivers` on slow thumb drives.
- **Fast native SHA256 verification:** Automatically checks `.sha256`, `.sha256sum`, or `SHA256SUMS` next to your ISO before wiping anything.
- **Zero-terminal Phase 2 auto-fix:** Boots a headless **Alpine Linux `standard`** rescue VM (`localhost.apkovl.tar.gz`) that supports Arch/CachyOS (`@`, `mkinitcpio`, `limine-mkinitcpio`, `systemd-boot`), Fedora/Nobara (`root` + separate `/boot`, `dracut`, `GRUB2`), and Ubuntu/Debian (`@rootfs`, `update-initramfs`, `GRUB`).
- **Live Output & Logging:** Color-coded live log console with **Copy Log** and **Open Log Folder** (`%TEMP%\PortableLinuxBuilder\run.log` & `portfix-serial.log`).

## What You Need
- A **Windows 10 or 11** PC with an internet connection
- An **external USB SSD** or fast USB drive (**32 GB or larger**; plug into a **USB 3.0/3.2 port** — blue, red, or USB-C — to avoid slow speeds or write errors. A USB SSD is strongly recommended over a thumb drive for speed and reliability)
  > [!CAUTION]
  > **Everything currently on the USB drive you pick will be permanently erased.** Back up anything important first.
- A Linux installer file ending in **`.iso`** (for example: [Ubuntu](https://ubuntu.com/download/desktop), [Linux Mint](https://linuxmint.com/download.php), [CachyOS](https://cachyos.org/download/), or [Nobara](https://nobaraproject.org/download-nobara/))

---

## Step-by-Step Guide

1. **Download** `PortableLinuxBuilder-v2.0.4.exe` from [**Releases**](https://github.com/pittyright-sudo/portable-linux-drive/releases/latest).
2. **Plug in your USB drive (external ssd or flash drive)** into a **USB 3.0/3.2 port** (usually blue, red, or USB-C) to avoid slow speeds or write errors.
3. **Launch the app:** Double-click **`PortableLinuxBuilder-v2.0.4.exe`** and click **Yes** when Windows asks for Administrator permission.
4. **Pick your USB drive** in Card 1 and click **Browse** in Card 2 to pick your `.iso` file.
5. **Click Start Build**, verify the drive details in the popup, type **`ERASE`** (all caps), and click **Erase & Start Build**.
6. **Install Linux in the VirtualBox window:**
   - Click the **Install** button on the Linux screen and follow the normal prompts.
   - When asked where to install, choose **Erase disk** on `VBOX HARDDISK` *(keep default `btrfs` or `ext4`; leave **LVM** and **Encryption** off)*.
   - When installation finishes, **uncheck "Restart now"** and **shut down** that Linux window (Power menu → **Shut Down**).
7. **Wait 1–2 minutes:** Leave Portable Linux Builder open! Once the Linux window closes, Phase 2 runs automatically in the background and shows **`All Done!`**.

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

## Power-User CLI & Building From Source
- **CLI launchers (still included in repo):** `Make-Portable-Linux.bat` (interactive CLI) and `Test-Portable-Linux.bat` (`-TestMode`). PowerShell switches: `-TestMode`, `-TestDiskSizeGB <N>`, `-FixOnly`, `-SkipDrivers`.
- **Build `.exe` from source:** Requires Rust (`cargo`) + Visual Studio Build Tools 2022 (no Node.js needed):
  ```powershell
  cd gui\src-tauri
  cargo build --release
  ```

## Files in This Repository
- `gui/` — Tauri v2 desktop app (Rust backend + vanilla HTML/CSS/JS frontend)
- `Make-Portable-Linux.ps1` — Core automated engine (embedded inside the `.exe`)
- `portable-fix.sh` — Cross-distro portability script (embedded inside the `.exe`)
- `Make-Portable-Linux.bat` / `Test-Portable-Linux.bat` — CLI launchers
- `CHANGELOG.md` — Version history
- `LICENSE` — MIT License

<img width="1642" height="991" alt="image" src="https://github.com/user-attachments/assets/24f45820-e1ff-47d9-8b11-73ab481f9a7a" />
<img width="1040" height="607" alt="image" src="https://github.com/user-attachments/assets/96f85a22-9d75-49d2-803d-23f8e7677627" />
