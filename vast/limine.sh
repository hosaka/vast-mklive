#!/bin/bash
#
# Install limine on a system that void-installer just installed. UEFI only.
#
# Usage: vast-limine <root partition>
#
# void-installer only knows grub, so in its BootLoader menu choose "Manage
# bootloader otherwise" create and mount the EFI system partition at /boot. Since
# limine only reads vfat partitions, don't forget to format it to FAT32.
#
# Copies limine to EFI/limine on the ESP, lets limen write limine.conf with the
# kernel command line and the kernel entries, and adds a UEFI boot entry. On the
# installed system, limen's kernel hook keeps the entries current.

set -euo pipefail

die() {
  echo "vast-limine: $*" >&2
  exit 1
}

[ $# -eq 1 ] || die "usage: vast-limine <root partition>, e.g. /dev/sda2"
root=$1
[ "$(id -u)" -eq 0 ] || die "must run as root"
[ -b "$root" ] || die "$root is not a block device"
[ -d /sys/firmware/efi ] || die "the live system did not boot with UEFI, limine is only set up for UEFI"

target=$(mktemp -d /mnt/vast-limine.XXXXXX)
cleanup() {
  umount -R "$target" 2>/dev/null || :
  rmdir "$target"
}
trap cleanup EXIT

mount "$root" "$target"
# after vast-btrfs the system is in @, the default subvolume is the top level
if [ ! -e "$target/etc/fstab" ] && [ -e "$target/@/etc/fstab" ]; then
  umount "$target"
  mount -o subvol=/@ "$root" "$target"
fi
limen=$target/usr/bin/limen
grep -qE '^\S+\s+/boot\s+vfat\s' "$target/etc/fstab" ||
  die "$root has no vfat /boot in /etc/fstab, mount the EFI system partition at /boot in void-installer"
[ -f "$target/usr/share/limine/BOOTX64.EFI" ] || die "limine is not installed on $root"
[ -x "$limen" ] || die "limen is not installed on $root"

# /boot is mounted with the installed system's fstab
for dir in dev proc sys; do
  mount --rbind "/$dir" "$target/$dir"
  mount --make-rslave "$target/$dir"
done
chroot "$target" mount /boot

efidir=$target/boot/EFI/limine
mkdir -p "$efidir"
cp "$target/usr/share/limine/BOOTX64.EFI" "$efidir/"
[ -f "$efidir/limine.conf" ] || echo "timeout: 3" >"$efidir/limine.conf"

cmdline="root=UUID=$(blkid -o value -s UUID "$root") ro loglevel=4"
# limen wants the root subvolume named on btrfs, because rollbacks rewrite it
if [ "$(findmnt -no FSTYPE --mountpoint "$target")" = btrfs ]; then
  cmdline+=" rootflags=subvol=$(findmnt -no FSROOT --mountpoint "$target")"
fi

# --root makes limen use the installed system's /etc/limen.conf and /boot. The
# running kernel is the live system's, so init gets the command line to use.
"$limen" --root "$target" init --cmdline "$cmdline" >/dev/null
"$limen" --root "$target" sync

# last, so that running it again after an error does not add a second entry
esp=$(findmnt -no SOURCE "$target/boot")
efibootmgr --quiet --create --label "Vast Linux" --loader '\EFI\limine\BOOTX64.EFI' \
  --disk "/dev/$(lsblk -no PKNAME "$esp")" --part "$(cat "/sys/class/block/${esp##*/}/partition")"

echo "vast-limine: done, $esp boots limine with $root as the root filesystem"
