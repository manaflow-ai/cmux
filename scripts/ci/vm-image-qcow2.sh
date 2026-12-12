#!/usr/bin/env bash
# Turns a cmux VM image's root filesystem into a compressed qcow2 disk and its sha256, the second format of the
# layered image beside the Freestyle snapshot chain, for hosts that run agent VMs themselves (libvirt, Proxmox,
# plain QEMU/KVM). Usage:
#
#   vm-image-qcow2.sh --rootfs-tar ROOTFS.tar[.zst] --out NAME.qcow2 [--size-mib N] [--label L]
#   curl ... | vm-image-qcow2.sh --rootfs-tar - --decompress zst --out NAME.qcow2
#   vm-image-qcow2.sh --raw DISK.raw --out NAME.qcow2
#
# --rootfs-tar: a tarball of the guest's root filesystem (qcow2-export.ts writes one with numeric owners, xattrs
# and ACLs). It is unpacked and written into a new ext4 filesystem (mkfs.ext4 -d) as root (sudo -n), or inside
# one fakeroot session where there is no root, so owners and modes survive. fakeroot routes every file's syscalls
# through one daemon: a 2.6 GB rootfs ran past 70 minutes that way (run 48813537043). --rootfs-tar - reads the
# tarball from stdin (--decompress zst|gz|none), so a caller streams it from R2 with no staged copy on disk. The filesystem is sized from the tree (used bytes
# plus a quarter plus 1 GiB, at least 2 GiB) unless --size-mib says otherwise; the host grows it at create
# (qemu-img resize, then resize2fs in the guest). It is a bare filesystem with no partition table or boot loader:
# a host boots it with direct kernel boot (the guest's own /boot/vmlinuz and initrd, root=/dev/vda).
# --raw: an existing raw disk image, converted as is.
#
# Writes NAME.qcow2 (zlib-compressed clusters, qemu-img convert -c) and NAME.qcow2.sha256 in `sha256sum` format
# (`<hex>  NAME.qcow2`), so `sha256sum -c NAME.qcow2.sha256` verifies it in the same directory. Prints
# `QCOW2 <path> <sha256> <bytes>` last. Needs qemu-img (qemu-utils), and for --rootfs-tar mkfs.ext4 (e2fsprogs),
# fakeroot and zstd when the tarball is compressed.
set -euo pipefail

die() { echo "vm-image-qcow2: $*" >&2; exit 2; }

rootfs_tar="" raw="" out="" size_mib="" label="cmux-rootfs" decompress=""
while [ $# -gt 0 ]; do
  case "$1" in
    --rootfs-tar) rootfs_tar="${2:?}"; shift 2 ;;
    --raw) raw="${2:?}"; shift 2 ;;
    --out) out="${2:?}"; shift 2 ;;
    --size-mib) size_mib="${2:?}"; shift 2 ;;
    --label) label="${2:?}"; shift 2 ;;
    --decompress) decompress="${2:?}"; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ -n "$out" ] || die "--out is required"
case "$out" in *.qcow2) ;; *) die "--out must end in .qcow2" ;; esac
if [ -n "$rootfs_tar" ] && [ -n "$raw" ]; then die "give --rootfs-tar or --raw, not both"; fi
[ -n "$rootfs_tar" ] || [ -n "$raw" ] || die "give --rootfs-tar or --raw"
command -v qemu-img >/dev/null || die "qemu-img not found (apt-get install qemu-utils)"

out_dir="$(cd "$(dirname "$out")" && pwd)"
out="$out_dir/$(basename "$out")"
work="$(mktemp -d "${TMPDIR:-/tmp}/vm-image-qcow2.XXXXXX")"
# Root for the unpack and mkfs when there is one: real owners, no fakeroot daemon in every syscall.
if [ "$(id -u)" = 0 ]; then as_root=""; elif sudo -n true 2>/dev/null; then as_root="sudo -n"; else as_root="fakeroot --"; fi
trap '$as_root rm -rf "$work" 2>/dev/null || { chmod -R u+rwX "$work" 2>/dev/null; rm -rf "$work"; }' EXIT
phase_start=$SECONDS
phase() { echo "vm-image-qcow2: $1 took $((SECONDS - phase_start))s ($(df -h --output=avail "$work" | tail -1 | tr -d " ") free)"; phase_start=$SECONDS; }

if [ -n "$rootfs_tar" ]; then
  [ "$rootfs_tar" = - ] || [ -f "$rootfs_tar" ] || die "no such tarball: $rootfs_tar"
  command -v mkfs.ext4 >/dev/null || die "mkfs.ext4 not found (apt-get install e2fsprogs)"
  [ "$as_root" != "fakeroot --" ] || command -v fakeroot >/dev/null || die "fakeroot not found (apt-get install fakeroot)"
  if [ -z "$decompress" ]; then
    case "$rootfs_tar" in *.zst) decompress=zst ;; *.gz) decompress=gz ;; *) decompress=none ;; esac
  fi
  case "$decompress" in
    zst) command -v zstd >/dev/null || die "zstd not found"; decompress="zstd -dc -T0" ;;
    gz) decompress="gzip -dc" ;;
    none) decompress="cat" ;;
    *) die "--decompress must be zst, gz or none" ;;
  esac
  [ "$rootfs_tar" != - ] || rootfs_tar=/dev/stdin
  raw="$work/rootfs.raw"
  # One session for the unpack and the mkfs: under fakeroot the owners tar records exist only in its database.
  # No --acls: a fakeroot unpack sets none ("Operation not supported" for every file) and the guest uses none
  # (#68034 unpacks a host rootfs the same way).
  $as_root env WORK="$work" TARBALL="$rootfs_tar" DECOMPRESS="$decompress" SIZE_MIB="$size_mib" LABEL="$label" \
    bash -euo pipefail -c '
      mkdir "$WORK/root"
      $DECOMPRESS < "$TARBALL" | tar -x --numeric-owner --xattrs -p -f - -C "$WORK/root"
      echo "vm-image-qcow2: unpacked $(du -s -h --apparent-size "$WORK/root" | cut -f1)"
      if [ -z "$SIZE_MIB" ]; then
        used_kib="$(du -s -k --apparent-size "$WORK/root" | cut -f1)"
        SIZE_MIB=$(( used_kib / 1024 * 5 / 4 + 1024 ))
        [ "$SIZE_MIB" -ge 2048 ] || SIZE_MIB=2048
      fi
      truncate -s "${SIZE_MIB}M" "$WORK/rootfs.raw"
      mkfs.ext4 -q -F -L "$LABEL" -E root_owner=0:0 -d "$WORK/root" "$WORK/rootfs.raw"
      rm -rf "$WORK/root"
      chmod a+r "$WORK/rootfs.raw"
    '
  phase "unpack and mkfs.ext4"
fi
[ -f "$raw" ] || die "no such raw image: $raw"

tmp_out="$work/$(basename "$out")"
qemu-img convert -q -c -f raw -O qcow2 -o compression_type=zlib "$raw" "$tmp_out"
qemu-img check -q "$tmp_out"
phase "qemu-img convert"
qemu-img compare -q -f raw -F qcow2 "$raw" "$tmp_out"
mv -f "$tmp_out" "$out"
phase "qemu-img check and compare"

digest="$(sha256sum "$out" | cut -d' ' -f1)"
printf '%s  %s\n' "$digest" "$(basename "$out")" > "$out.sha256"
bytes="$(stat -c %s "$out")"
echo "QCOW2 $out $digest $bytes"
