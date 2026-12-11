#!/bin/bash
#
# Move a system that void-installer just installed on btrfs into subvolumes.
# Run it before vast-limine, the root is then mounted with subvol=/@.
#
# Usage: vast-btrfs <root partition>
#
# void-installer puts the system in the top-level subvolume, which a limen
# rollback cannot replace. Every subvolume is on the top level, so a rollback
# swaps @ alone, /var/db/xbps stays in @ with the files it describes:
#
#   @           /
#   @home       /home
#   @varlog     /var/log
#   @snapshots  /.snapshots
#   @xbpscache  /var/cache/xbps
#   @vartmp     /var/tmp
#
# The default subvolume stays the top level, limen names the root by path.

set -euo pipefail

die() {
  echo "vast-btrfs: $*" >&2
  exit 1
}

# ssd, discard=async and space_cache=v2 are already the defaults
options=noatime,compress=zstd:3

subvolumes=(
  @home:/home
  @varlog:/var/log
  @snapshots:/.snapshots
  @xbpscache:/var/cache/xbps
  @vartmp:/var/tmp
)

[ $# -eq 1 ] || die "usage: vast-btrfs <root partition>, e.g. /dev/sda2"
root=$1
[ "$(id -u)" -eq 0 ] || die "must run as root"
[ -b "$root" ] || die "$root is not a block device"
[ "$(blkid -o value -s TYPE "$root")" = btrfs ] || die "$root is not btrfs"
! findmnt -n --source "$root" >/dev/null || die "$root is mounted, unmount it first"

top=$(mktemp -d /mnt/vast-btrfs.XXXXXX)
cleanup() {
  umount "$top" 2>/dev/null || :
  rmdir "$top"
}
trap cleanup EXIT

mount -o subvolid=5 "$root" "$top"
[ -z "$(btrfs subvolume list "$top")" ] || die "$root already has subvolumes, nothing was changed"
[ -f "$top/etc/fstab" ] || die "$root has no /etc/fstab, install with void-installer first"
# with GRUB, /boot would move into @ behind its back
grep -qE '^\S+\s+/boot\s+vfat\s' "$top/etc/fstab" ||
  die "$root has no vfat /boot in /etc/fstab, mount the EFI system partition at /boot in void-installer"

uuid=$(blkid -o value -s UUID "$root")
fstab=$top/@/etc/fstab

mounts() {
  awk -v dir="$1" '$1 !~ /^#/ && $2 == dir { found = 1 } END { exit !found }' "$fstab"
}

echo "vast-btrfs: moving the system into @"
btrfs subvolume snapshot "$top" "$top/@" >/dev/null

fstab_lines=()
for entry in "${subvolumes[@]}"; do
  name=${entry%%:*}
  dir=${entry#*:}
  if mounts "$dir"; then
    echo "vast-btrfs: $dir is already in /etc/fstab, skipping $name"
    continue
  fi

  echo "vast-btrfs: creating $name for $dir"
  src=$top/@$dir
  mkdir -p "$src"
  btrfs subvolume create "$top/$name" >/dev/null
  chown "$(stat -c %u:%g "$src")" "$top/$name"
  chmod "$(stat -c %a "$src")" "$top/$name"
  cp -a --reflink=always "$src/." "$top/$name/"
  # the empty directory stays in @ as the mount point
  find "$src" -mindepth 1 -maxdepth 1 -exec rm -rf --one-file-system {} +
  fstab_lines+=("UUID=$uuid $dir btrfs $options,subvol=/$name 0 0")
done

awk -v opts="$options,subvol=/@" '
  $1 !~ /^#/ && $2 == "/" && $3 == "btrfs" { $4 = opts; found = 1 }
  { print }
  END { exit !found }' "$fstab" >"$fstab.vast" || die "no btrfs / in /etc/fstab"
[ ${#fstab_lines[@]} -eq 0 ] || printf '%s\n' "${fstab_lines[@]}" >>"$fstab.vast"
cat "$fstab.vast" >"$fstab"
rm "$fstab.vast"

# last, until here the top level still holds the installed system
echo "vast-btrfs: removing the system from the top level"
find "$top" -mindepth 1 -maxdepth 1 -not -name '@*' -exec rm -rf --one-file-system {} +

echo "vast-btrfs: done, install limine with: doas vast-limine $root"
