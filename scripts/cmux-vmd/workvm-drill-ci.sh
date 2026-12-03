#!/usr/bin/env bash
# The work-machine loss drill as one command on a KVM runner (what vmd-workvm-drill.yml runs, step for step):
#   cmux-ci test --route actions --timeout 2700 -- bash scripts/cmux-vmd/workvm-drill-ci.sh
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
ROOTFS_URL=https://s3.amazonaws.com/spec.ccfc.min/firecracker-ci/v1.15/x86_64/ubuntu-24.04.squashfs
ROOTFS_SHA256=68321e0482baeb3844dafe8a6b08a6902401a7afc41fbfd8c3d9ea08aadd244f
T="${RUNNER_TEMP:-$(mktemp -d)}"
[ -e /dev/kvm ] || { echo "workvm-drill-ci: no /dev/kvm on $(hostname)" >&2; exit 3; }
sudo chmod 666 /dev/kvm
nproc; free -m; df -h /

echo "::group::tools"
command -v jq >/dev/null || timeout 300 sudo apt-get install -y -qq jq >/dev/null
echo "::endgroup::"
echo "::group::build"
command -v cargo >/dev/null || { curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain none; . "$HOME/.cargo/env"; }
mkdir -p "$T/bins"
# CARGO_TARGET_DIR may point anywhere on a runner: take the binaries' paths from cargo itself.
(cd cmux-tui && timeout 1500 cargo build --release --locked -p cmux-vmd --bin cmux-vmd --bin cmux-vmd-guest \
   --message-format=json-render-diagnostics) \
  | jq -r 'select(.reason == "compiler-artifact" and .executable != null) | .executable' \
  | while read -r exe; do install -m 0755 "$exe" "$T/bins/"; done
ls -la "$T/bins"
[ -x "$T/bins/cmux-vmd" ] && [ -x "$T/bins/cmux-vmd-guest" ]
echo "::endgroup::"

echo "::group::tools"
timeout 300 sudo apt-get install -y -qq e2fsprogs fakeroot zstd jq nftables squashfs-tools bc iproute2 >/dev/null \
  || { timeout 300 sudo apt-get update -qq && timeout 300 sudo apt-get install -y -qq e2fsprogs fakeroot zstd jq nftables squashfs-tools bc iproute2 >/dev/null; }
echo "::endgroup::"

echo "::group::bundle"
w="$T/rootfs"; mkdir -p "$w"
timeout 300 curl -fsSL --retry 5 --retry-all-errors -o "$w/u.squashfs" "$ROOTFS_URL"
echo "$ROOTFS_SHA256  $w/u.squashfs" | sha256sum -c -
sudo unsquashfs -q -d "$w/root" "$w/u.squashfs"
sudo tar -C "$w/root" --numeric-owner -cf - . | zstd -q -T0 -3 -o "$w/rootfs.tar.zst"
sudo rm -rf "$w/root"
ROOTFS_FREE_MIB=256 timeout 600 bash scripts/cmux-vmd/host-artifacts.sh bundle --bins "$T/bins" \
  --out "$T/bundle" --rootfs-tar "$w/rootfs.tar.zst"
ls -la "$T/bundle/bin" "$T/bundle/images/autocloud"
echo "::endgroup::"

rc=0
timeout 1500 sudo -E bash scripts/cmux-vmd/workvm-drill.sh --bins "$T/bins" --bundle "$T/bundle" \
  --mem-mib 256 --out "$T/drill" || rc=$?
sudo rm -f "$T/drill/token"
exit "$rc"
