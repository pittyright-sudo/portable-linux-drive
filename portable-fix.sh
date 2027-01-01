#!/usr/bin/env bash
# portable-fix.sh
# Runs inside the Linux LIVE session in the VM AFTER the OS installer finishes (do NOT reboot first):
#     sudo mkdir -p /tmp/pf && sudo mount -L PORTFIX /tmp/pf && sudo bash /tmp/pf/portable-fix.sh -y
#
# Options:
#   -y, --yes       Skip confirmation prompt (fully automatic)
#   --skip-drivers  Skip downloading/installing extra GPU/ucode packages (faster on slow USB drives)
#   /dev/sdX        Optional explicit target disk path

set -euo pipefail
[[ $EUID -eq 0 ]] || exec sudo bash "$0" "$@"

ASSUME_YES=0
SKIP_DRIVERS="${PORTFIX_SKIP_DRIVERS:-0}"
TARGET_ARG=""
for arg in "$@"; do
  case "$arg" in
    -y|--yes)       ASSUME_YES=1 ;;
    --skip-drivers) SKIP_DRIVERS=1 ;;
    /dev/*)         TARGET_ARG="$arg" ;;
  esac
done

MNT=/tmp/portable-root
ESP_GUID="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"

die() { echo -e "\n[ERROR] $*" >&2; exit 1; }
say() { echo -e "\n==> $*"; }

# ---------- 1. Locate the target disk ----------
disk="$TARGET_ARG"
if [[ -z "$disk" ]]; then
  esp_list="$(
    lsblk -lnpo NAME,PARTTYPE,PKNAME \
      | awk -v g="$ESP_GUID" 'tolower($2)==g {print $3}' \
      | sort -u \
      | grep -v '^/dev/sr' || true
  )"
  mapfile -t cands <<< "$esp_list"
  # Remove empty entries if esp_list was empty
  if [[ -z "$esp_list" ]]; then cands=(); fi
  (( ${#cands[@]} == 1 )) || die "Expected exactly one disk with an EFI partition, found: ${cands[*]:-none}. Run: bash $0 /dev/sdX"
  disk="${cands[0]}"
fi

[[ -b "$disk" ]] || die "Not a block device: $disk"

echo "Target disk:"
lsblk -o NAME,SIZE,MODEL,FSTYPE,LABEL "$disk"
if (( ! ASSUME_YES )); then
  read -rp $'\nIs this the external SSD you just installed Linux on? [y/N] ' ok
  [[ "$ok" =~ ^[Yy]$ ]] || die "Aborted by user."
else
  echo "Auto-confirmed (-y)."
fi

# ---------- 2. Find ESP and largest Linux root partition ----------
esp="$(lsblk -lnpo NAME,PARTTYPE "$disk" | awk -v g="$ESP_GUID" 'tolower($2)==g {print $1; exit}')"
[[ -n "$esp" ]] || die "No EFI System Partition found on $disk."

root=""; rootsize=0; rootfs=""
parts_out="$(lsblk -nbpPo NAME,FSTYPE,SIZE,TYPE "$disk")"
while read -r line; do
  [[ -z "$line" ]] && continue
  NAME=""; FSTYPE=""; SIZE=0; TYPE=""
  eval "$line"
  [[ "$TYPE" == part ]] || continue
  case "$FSTYPE" in
    btrfs|ext4|xfs|f2fs|crypto_LUKS) ;;
    *) continue ;;
  esac
  if (( SIZE > rootsize )); then
    root="$NAME"; rootsize="$SIZE"; rootfs="$FSTYPE"
  fi
done <<< "$parts_out"

[[ -n "$root" ]] || die "No Linux root partition found on $disk."

opened_luks=0
if [[ "$rootfs" == crypto_LUKS ]]; then
  if (( ASSUME_YES )); then
    die "Encrypted LUKS root detected. Cannot auto-unlock headlessly; run portable-fix.sh interactively."
  fi
  echo "Root partition is encrypted. Enter your disk passphrase:"
  cryptsetup open "$root" portableroot
  opened_luks=1
  root=/dev/mapper/portableroot
  rootfs="$(blkid -o value -s TYPE "$root")"
fi

resolv_bak=""
cleanup() {
  if [[ -n "$resolv_bak" && -e "$resolv_bak" ]]; then
    mv -f "$resolv_bak" "$MNT/etc/resolv.conf" 2>/dev/null || true
  fi
  umount -R "$MNT" 2>/dev/null || true
  if (( opened_luks )); then
    cryptsetup close portableroot 2>/dev/null || true
  fi
}
trap cleanup EXIT

# ---------- 3. Mount root, optional /boot, and EFI partition ----------
mkdir -p "$MNT"
if [[ "$rootfs" == btrfs ]]; then
  mkdir -p /tmp/btrtop
  mount -o subvolid=5 "$root" /tmp/btrtop
  sub=""
  for cand in @ root @rootfs; do
    if [[ -d "/tmp/btrtop/$cand/etc" ]]; then
      sub="$cand"
      break
    fi
  done
  umount /tmp/btrtop
  if [[ -n "$sub" ]]; then
    say "Detected btrfs root subvolume: $sub"
    mount -o subvol="$sub" "$root" "$MNT"
  else
    mount "$root" "$MNT"
  fi
else
  mount "$root" "$MNT"
fi

[[ -f "$MNT/etc/fstab" ]] || die "Mounted $root, but /etc/fstab was not found."

# Mount separate /boot partition if present (common on Fedora/Nobara)
boot_spec="$(awk '$1 !~ /^#/ && $2=="/boot" {print $1; exit}' "$MNT/etc/fstab")"
if [[ -n "$boot_spec" ]]; then
  boot_dev=""
  case "$boot_spec" in
    UUID=*)     boot_dev="$(blkid -U "${boot_spec#UUID=}" 2>/dev/null || true)" ;;
    LABEL=*)    boot_dev="$(blkid -L "${boot_spec#LABEL=}" 2>/dev/null || true)" ;;
    PARTUUID=*) boot_dev="$(blkid -t "$boot_spec" -o device 2>/dev/null | head -n1 || true)" ;;
    /dev/*)     boot_dev="$boot_spec" ;;
  esac
  if [[ -n "$boot_dev" && -b "$boot_dev" && "$boot_dev" != "$esp" ]]; then
    mkdir -p "$MNT/boot"
    mount "$boot_dev" "$MNT/boot"
    say "Mounted separate /boot partition: $boot_dev"
  fi
fi

espmp="$(awk '$1 !~ /^#/ && $3=="vfat" {print $2; exit}' "$MNT/etc/fstab")"
espmp="${espmp:-/boot/efi}"
mkdir -p "$MNT$espmp"
mount "$esp" "$MNT$espmp"
say "Mounted root=$root ($rootfs) and ESP=$esp at $espmp"

# Mount proper pseudo-filesystems (arch-chroot style) so mkinitcpio/dracut/grub work on all distros
mount -t proc proc "$MNT/proc"
mount -t sysfs sysfs "$MNT/sys"
mount --rbind /dev "$MNT/dev"
mount -t devpts devpts "$MNT/dev/pts" 2>/dev/null || true
mount -t tmpfs tmpfs "$MNT/dev/shm" 2>/dev/null || true
mount -t tmpfs tmpfs "$MNT/run" 2>/dev/null || true
mount -t tmpfs tmpfs "$MNT/tmp" 2>/dev/null || true
[[ -e "$MNT/dev/fd" ]]     || ln -sf /proc/self/fd   "$MNT/dev/fd"     2>/dev/null || true
[[ -e "$MNT/dev/stdin" ]]  || ln -sf /proc/self/fd/0 "$MNT/dev/stdin"  2>/dev/null || true
[[ -e "$MNT/dev/stdout" ]] || ln -sf /proc/self/fd/1 "$MNT/dev/stdout" 2>/dev/null || true
[[ -e "$MNT/dev/stderr" ]] || ln -sf /proc/self/fd/2 "$MNT/dev/stderr" 2>/dev/null || true
[[ -e "$MNT/etc/mtab" ]]   || ln -sf /proc/self/mounts "$MNT/etc/mtab" 2>/dev/null || true
if [[ -d /sys/firmware/efi/efivars && -d "$MNT/sys/firmware/efi/efivars" ]]; then
  mount -t efivarfs efivarfs "$MNT/sys/firmware/efi/efivars" 2>/dev/null || true
fi
# Temporarily supply host DNS inside chroot (restored on exit)
if [[ -s /etc/resolv.conf ]]; then
  if [[ -L "$MNT/etc/resolv.conf" || -e "$MNT/etc/resolv.conf" ]]; then
    resolv_bak="$MNT/etc/.resolv.conf.portfix.bak"
    mv -f "$MNT/etc/resolv.conf" "$resolv_bak" 2>/dev/null || resolv_bak=""
  fi
  cp -L /etc/resolv.conf "$MNT/etc/resolv.conf" 2>/dev/null || true
fi

# ---------- 4. Apply portability fixes inside chroot ----------
chroot "$MNT" env ESP="$espmp" SKIP_DRIVERS="$SKIP_DRIVERS" bash -s <<'CHROOT'
set -e

echo "== [1/3] Configuring hardware-independent initramfs =="
if command -v mkinitcpio >/dev/null && [[ -f /etc/mkinitcpio.conf ]]; then
  for f in /etc/mkinitcpio.conf /etc/mkinitcpio.conf.d/*.conf; do
    [[ -f "$f" ]] || continue
    if grep -Eq '^[[:space:]]*HOOKS=.*\bautodetect\b' "$f"; then
      sed -i -E '/^[[:space:]]*HOOKS=/ s/[[:space:]]*\bautodetect\b//' "$f"
      echo "  Removed 'autodetect' from HOOKS in $f"
    fi
  done
elif command -v dracut >/dev/null; then
  mkdir -p /etc/dracut.conf.d
  echo 'hostonly="no"' > /etc/dracut.conf.d/90-portable.conf
  echo "  Set hostonly=no in /etc/dracut.conf.d/90-portable.conf"
elif command -v update-initramfs >/dev/null; then
  if [[ -f /etc/initramfs-tools/initramfs.conf ]]; then
    sed -i -E 's/^MODULES=.*/MODULES=most/' /etc/initramfs-tools/initramfs.conf
    echo "  Set MODULES=most in /etc/initramfs-tools/initramfs.conf"
  fi
else
  echo "  WARNING: Unknown initramfs tool - skipped config."
fi

echo "== [2/3] Removing VM-only tools, adding common hardware drivers & rebuilding initramfs =="
if command -v pacman >/dev/null; then
  rm -f /var/lib/pacman/db.lck
  vmpkgs=$(pacman -Qq virtualbox-guest-utils virtualbox-guest-utils-nox qemu-guest-agent spice-vdagent open-vm-tools xf86-video-vmware 2>/dev/null || true)
  if [[ -n "$vmpkgs" ]]; then
    pacman -Rns --noconfirm $vmpkgs || true
  else
    echo "  No VM-only packages found."
  fi
  if [[ "$SKIP_DRIVERS" == "1" ]]; then
    echo "  Skipping extra driver downloads (--skip-drivers / slow USB flash drive mode)."
  else
    pkgs="vulkan-radeon vulkan-intel intel-media-driver amd-ucode intel-ucode linux-firmware"
    pacman -Q mesa-git >/dev/null 2>&1 || pkgs="mesa $pkgs"
    pacman -Sy --needed --noconfirm $pkgs \
      || echo "  WARNING: Could not install all driver packages (offline?). Run driver setup after first real boot."
    if grep -q '^\[multilib\]' /etc/pacman.conf 2>/dev/null; then
      l32pkgs="lib32-vulkan-radeon lib32-vulkan-intel"
      pacman -Q lib32-mesa-git >/dev/null 2>&1 || l32pkgs="lib32-mesa $l32pkgs"
      pacman -S --needed --noconfirm $l32pkgs || true
    fi
  fi
  if command -v limine-mkinitcpio >/dev/null; then
    echo "  Rebuilding initramfs with limine-mkinitcpio..."
    limine-mkinitcpio
  elif command -v limine-update >/dev/null; then
    echo "  Rebuilding initramfs with limine-update..."
    limine-update
  elif command -v mkinitcpio >/dev/null; then
    echo "  Rebuilding initramfs with mkinitcpio -P..."
    mkinitcpio -P
  fi
elif command -v apt-get >/dev/null; then
  echo "  Detected Debian/Ubuntu family (generic drivers are normally already included)."
  if [[ "$SKIP_DRIVERS" != "1" ]]; then
    apt-get update -qq || true
  fi
  apt-get purge -y virtualbox-guest-utils virtualbox-guest-x11 open-vm-tools spice-vdagent 2>/dev/null || true
  if command -v update-initramfs >/dev/null; then
    update-initramfs -u -k all
  fi
elif command -v dnf >/dev/null; then
  echo "  Detected Fedora/RHEL family (generic drivers are normally already included)."
  dnf remove -y virtualbox-guest-additions open-vm-tools spice-vdagent 2>/dev/null || true
  if command -v dracut >/dev/null; then
    if command -v dracut-rebuild >/dev/null; then
      dracut-rebuild
    else
      dracut --regenerate-all --force
    fi
  fi
fi

echo "== [3/3] Installing universal UEFI fallback loader \\EFI\\BOOT\\BOOTX64.EFI =="
mkdir -p "$ESP/EFI/BOOT"
if [[ -f "$ESP/EFI/systemd/systemd-bootx64.efi" ]]; then
  cp -f "$ESP/EFI/systemd/systemd-bootx64.efi" "$ESP/EFI/BOOT/BOOTX64.EFI"
  echo "  Installed systemd-boot fallback."
elif command -v grub-install >/dev/null && [[ -d /boot/grub ]]; then
  grub-install --target=x86_64-efi --efi-directory="$ESP" --removable --no-nvram
  echo "  Installed GRUB fallback."
elif [[ -f "$ESP/EFI/fedora/shimx64.efi" ]]; then
  cp -f "$ESP/EFI/fedora/shimx64.efi" "$ESP/EFI/BOOT/BOOTX64.EFI"
  [[ -f "$ESP/EFI/fedora/mmx64.efi" ]] && cp -f "$ESP/EFI/fedora/mmx64.efi" "$ESP/EFI/BOOT/mmx64.efi"
  [[ -f "$ESP/EFI/fedora/grubx64.efi" ]] && cp -f "$ESP/EFI/fedora/grubx64.efi" "$ESP/EFI/BOOT/grubx64.efi"
  echo "  Installed Fedora signed shim/GRUB UEFI fallback."
elif [[ -f "$ESP/EFI/fedora/grubx64.efi" ]]; then
  cp -f "$ESP/EFI/fedora/grubx64.efi" "$ESP/EFI/BOOT/BOOTX64.EFI"
  echo "  Installed Fedora GRUB2 UEFI fallback."
elif command -v grub2-install >/dev/null && [[ -d /boot/grub2 ]]; then
  grub2-install --target=x86_64-efi --efi-directory="$ESP" --removable --no-nvram --force
  echo "  Installed GRUB2 fallback."
elif [[ -f /usr/share/limine/BOOTX64.EFI ]]; then
  cp -f /usr/share/limine/BOOTX64.EFI "$ESP/EFI/BOOT/BOOTX64.EFI"
  if [[ -f /etc/default/limine ]]; then
    if grep -q ENABLE_LIMINE_FALLBACK /etc/default/limine; then
      sed -i -E 's/^#?[[:space:]]*ENABLE_LIMINE_FALLBACK=.*/ENABLE_LIMINE_FALLBACK=yes/' /etc/default/limine
    else
      echo 'ENABLE_LIMINE_FALLBACK=yes' >> /etc/default/limine
    fi
  fi
  echo "  Installed Limine fallback."
elif [[ -f "$ESP/EFI/BOOT/BOOTX64.EFI" ]]; then
  echo "  Fallback loader already exists."
else
  echo "  WARNING: Unknown bootloader - verify $ESP/EFI/BOOT/BOOTX64.EFI manually."
fi

if [[ -f "$ESP/EFI/BOOT/fbx64.efi" || -f "$ESP/EFI/BOOT/fbia32.efi" ]]; then
  rm -f "$ESP/EFI/BOOT/fbx64.efi" "$ESP/EFI/BOOT/fbia32.efi"
  echo "  Removed fbx64.efi/fbia32.efi from \\EFI\\BOOT (prevents UEFI Reset System reboot loop)."
fi

ls -lh "$ESP/EFI/BOOT/"
if [[ ! -s "$ESP/EFI/BOOT/BOOTX64.EFI" ]]; then
  echo "  ERROR: $ESP/EFI/BOOT/BOOTX64.EFI is missing or empty!" >&2
  exit 1
fi
CHROOT

sync
echo -e "\n================================================================="
echo " DONE - This SSD is now portable and ready for any UEFI PC."
if (( ASSUME_YES )) && [[ "${PORTFIX_NO_POWEROFF:-0}" != "1" ]]; then
  echo " Powering off automatically in 5 seconds (Ctrl+C to cancel)..."
  echo "================================================================="
  sleep 5
  poweroff
else
  echo "================================================================="
fi
