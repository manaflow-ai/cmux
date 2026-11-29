#!/usr/bin/env bash
# Workstream H before/after on a KVM pool runner: base (feat-cmux-next) daemon+guest, then this branch without and
# with --raw-guest-io, same image, same harness (vmd_transfer.py), n=$N, 5 MB. Scratch only under $W; the daemon
# runs in a capped scope with its own --root, port and token. Not shipped: lane scratch for PR #67475.
set -euo pipefail
N="${N:-20}"
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"
W="$(mktemp -d /tmp/vmd-h.XXXXXX)"
echo "== host $(hostname) $(nproc) vCPU kvm=$([ -e /dev/kvm ] && echo yes || echo no) load $(cut -d' ' -f1-3 /proc/loadavg)"
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q e2fsprogs fakeroot zstd squashfs-tools nftables iproute2 jq >/dev/null
sudo chmod 666 /dev/kvm || true

# Builds: this branch, then base (the branch's diff reversed).
cd "$repo/cmux-tui"
export CARGO_TARGET_DIR="$W/target"
cargo build -q --release -p cmux-vmd --bins
mkdir -p "$W/new" "$W/base"
cp "$CARGO_TARGET_DIR/release/cmux-vmd" "$CARGO_TARGET_DIR/release/cmux-vmd-guest" "$W/new/"
cd "$repo"
git apply -R "$here/change.patch" 2>/dev/null || patch -s -R -p1 < "$here/change.patch"
cd cmux-tui && cargo build -q --release -p cmux-vmd --bins
cp "$CARGO_TARGET_DIR/release/cmux-vmd" "$CARGO_TARGET_DIR/release/cmux-vmd-guest" "$W/base/"
cd "$repo" && { git apply "$here/change.patch" 2>/dev/null || patch -s -p1 < "$here/change.patch"; }
echo "== built base and new"

# Pinned firecracker and kernel (host-artifacts.sh pins), Firecracker CI's ubuntu-24.04 userland.
FC=v1.18.0
curl -fsSL -o "$W/fc.tgz" "https://github.com/firecracker-microvm/firecracker/releases/download/$FC/firecracker-$FC-x86_64.tgz"
tar -xzf "$W/fc.tgz" -C "$W" "release-$FC-x86_64/firecracker-$FC-x86_64"
FCBIN="$W/release-$FC-x86_64/firecracker-$FC-x86_64"
CI=https://s3.amazonaws.com/spec.ccfc.min/firecracker-ci/v1.15/x86_64
curl -fsSL -o "$W/vmlinux" "$CI/vmlinux-6.1.155"
curl -fsSL -o "$W/u.squashfs" "$CI/ubuntu-24.04.squashfs"
sha256sum "$W/fc.tgz" "$W/vmlinux" "$W/u.squashfs"
sudo unsquashfs -q -d "$W/sq" "$W/u.squashfs" >/dev/null
# /tmp on tmpfs as the rolled image has it (systemd's tmp.mount), so the first-write race is live in every arm.
if [ -f "$W/sq/usr/share/systemd/tmp.mount" ]; then
  sudo install -m 0644 "$W/sq/usr/share/systemd/tmp.mount" "$W/sq/etc/systemd/system/tmp.mount"
  sudo mkdir -p "$W/sq/etc/systemd/system/local-fs.target.wants"
  sudo ln -sfn ../tmp.mount "$W/sq/etc/systemd/system/local-fs.target.wants/tmp.mount"
  echo "== tmp.mount enabled"
fi
sudo tar -C "$W/sq" --numeric-owner --xattrs -cf - . | zstd -q -T0 -o "$W/u.tar.zst"
sudo rm -rf "$W/sq"
for v in base new; do
  bash "$repo/scripts/cmux-vmd/host-artifacts.sh" rootfs "$W/u.tar.zst" "$W/$v/cmux-vmd-guest" "$W/$v/rootfs.ext4.zst"
done

PORT=17171
openssl rand -hex 16 > "$W/token"
arm() { # LABEL VARIANT [FLAGS]
  local label="$1" v="$2"; shift 2
  local root="$W/root-$label"
  sudo mkdir -p "$root/images/default"
  sudo cp "$W/vmlinux" "$root/images/default/vmlinux"
  sudo zstd -q -d -f -o "$root/images/default/rootfs.ext4" "$W/$v/rootfs.ext4.zst"
  sudo systemd-run --scope -q -p CPUQuota=600% -p MemoryMax=12G --unit "vmd-h-$label-$$" \
    "$W/$v/cmux-vmd" --listen "127.0.0.1:$PORT" --token-file "$W/token" --root "$root" --firecracker "$FCBIN" \
    --warm-slots 2 "$@" > "$W/daemon-$label.log" 2>&1 &
  local pid=$!
  for _ in $(seq 1 100); do curl -fsS -o /dev/null -H "authorization: Bearer $(cat "$W/token")" "http://127.0.0.1:$PORT/v1/host" && break; sleep 0.2; done
  python3 "$here/vmd_transfer.py" --url "http://127.0.0.1:$PORT" --token-file "$W/token" --n "$N" --size-mb 5 --vcpus 2 --mem-mib 2048 \
    --label "$label" --out "$W/$label.json" || echo "== arm $label exit $?"
  sudo pkill -TERM -f -- "--root $root" || true
  wait "$pid" || true
  tail -5 "$W/daemon-$label.log"
}
arm base base
arm new-flag-off new
arm new-raw new --raw-guest-io
echo "== JSON"
for l in base new-flag-off new-raw; do jq -c '{label, summary, tmp_survives, errors: (.errors|length), first_errors: .errors[:3]}' "$W/$l.json" || true; done
