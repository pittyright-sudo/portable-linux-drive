# Portable Linux SSD Builder (Auto Mode)
**RECOMMENDED OS: CACHY OS**

A distributable Windows tool that turns an external SSD or USB drive into a **plug-and-play portable Linux drive** — without touching your internal Windows drive.

## What Is Going to Happen?
1. **Pick your drive & Linux file** — If you only have one external drive and one `.iso` file, the tool selects them for you automatically.
2. **One confirmation** — Type `ERASE` once to approve wiping that USB drive. Your main Windows drive is never touched or even visible to the installer.
3. **Automatic setup** — The tool installs **VirtualBox** (if not already installed) and prepares a temporary virtual PC. If Windows needs a one-time restart first, it restarts and picks back up automatically.
4. **Install Linux** — A window opens with the normal Linux installer. Click through it and **uncheck "Restart now"** when it finishes.
5. **One short command** — Open the Terminal inside that Linux window and paste the command shown on screen. It makes the drive boot on **any** PC and powers the window off automatically.
6. **Automatic cleanup** — The tool deletes the temporary virtual PC, brings your drive back online, and tells you it's done. After that, just plug the drive into any PC, tap the boot menu key (`F11`/`F12`/`F9`/`F8`), and pick it.

## What's Automated?
- **Auto-detects** your external drive (if only 1 non-system drive is attached) and your Linux ISO (if 1 `.iso` is in this folder or `Downloads`).
- **One safety confirmation**: type `ERASE` once to approve wiping the target drive.
- **Auto-enables Windows Hypervisor Platform** if Hyper-V / Memory Integrity is active, **saves your selections**, and **auto-resumes after reboot** via `RunOnce`.
- **Auto-installs VirtualBox** via `winget` if it isn't installed.
- **Auto-builds `portfix.iso`**, launches a UEFI VM with *only* your target SSD attached, and copies the one-line fix command to your clipboard.
- **Zero-prompt fix + auto-shutdown**: `portable-fix.sh -y` applies all portability fixes with no prompts and powers off the VM automatically.
- **Auto-detects VM shutdown**, removes the temporary VM, deletes temp files, brings your SSD back online in Windows, and prints the final layout.

# Portable Linux SSD Builder

Turn an external USB SSD or fast USB drive into a **plug-and-play portable Linux drive** right from Windows — **without touching or risking your Windows computer.**

> [!NOTE]
> Your main Windows drive is hidden from the tool and never attached to the installer, so you cannot accidentally erase Windows.

## What You Need
- A **Windows 10 or 11** PC with an internet connection
- An **external USB SSD** or fast USB drive (**32 GB or larger**)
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

## Testing Without a Real Drive

Want to try the tool safely before erasing a real drive? Double-click **`Test-Portable-Linux.bat`**. It uses a temporary virtual disk file instead of a real USB drive and lets you test-boot the finished result inside a fresh virtual machine.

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

## Files in This Folder
- `Make-Portable-Linux.bat` — One-click elevated launcher
- `Make-Portable-Linux.ps1` — Automated orchestrator (auto-detect, RunOnce resume, auto-cleanup)
- `portable-fix.sh` — Zero-prompt (`-y`) portability script (Arch/CachyOS, Debian/Ubuntu, Fedora)
- `README.md` — This guide
