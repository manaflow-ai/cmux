#!/usr/bin/env bash
# Run cold_bench.py end to end on one Linux runner with /dev/kvm, sudo and docker (a cmux-ci runner):
#   cmux-ci test --timeout 80 --artifact /tmp/cold-bench-out -- bash cmux-tui/crates/cmux-vmd/bench/ci_cold_bench.sh
# The store is a LOCAL STAND-IN: MinIO on loopback, not R2 (the numbers say so). "Another host" is a second
# cmux-vmd on a fresh, empty --root started after the first one stops: nothing local survives, only the store.
# Two daemons cannot run side by side on one host (slots share netns names), so A stops before B starts.
# Everything it makes lives under $OUT and $WORK; it stops only the daemons and the container it started.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../../../.." && pwd)"
OUT="${OUT:-${FAST_CHECKS_OUT:-/tmp/cold-bench-out}}"; WORK="$(mktemp -d /tmp/cold-bench.XXXXXX)"
mkdir -p "$OUT"
N="${N:-20}"; MEM_MIB="${MEM_MIB:-2048}"; DIRTY_MIB="${DIRTY_MIB:-1024}"
pid=""; ctr="cold-bench-minio-$$"
cleanup() {
  [ -n "$pid" ] && sudo kill "$pid" 2>/dev/null && wait "$pid" 2>/dev/null || true
  docker rm -f "$ctr" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "== tools"
sudo apt-get update -qq >/dev/null
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq e2fsprogs fakeroot zstd squashfs-tools nftables iproute2 jq >/dev/null

echo "== build cmux-vmd (release)"
t0=$(date +%s)
(cd "$repo/cmux-tui" && cargo build --release -q -p cmux-vmd --bin cmux-vmd --bin cmux-vmd-guest)
echo "build_s=$(( $(date +%s) - t0 ))"
bins="$WORK/bins"; mkdir -p "$bins"
tdir="$(cd "$repo/cmux-tui" && cargo metadata --format-version 1 --no-deps | jq -r .target_directory)"
cp "$tdir/release/cmux-vmd" "$tdir/release/cmux-vmd-guest" "$bins/"

echo "== guest image (Firecracker CI ubuntu-24.04 + cmux-vmd-guest, the host-artifacts.sh recipe)"
curl -fsSL --retry 5 -o "$WORK/ubuntu.squashfs" \
  https://s3.amazonaws.com/spec.ccfc.min/firecracker-ci/v1.15/x86_64/ubuntu-24.04.squashfs
sudo unsquashfs -q -d "$WORK/sq" "$WORK/ubuntu.squashfs" >/dev/null
sudo tar -C "$WORK/sq" --numeric-owner -cf - . | zstd -q -T0 -o "$WORK/rootfs.tar.zst"
sudo rm -rf "$WORK/sq"
bash "$repo/scripts/cmux-vmd/host-artifacts.sh" bundle --bins "$bins" --out "$WORK/bundle" --rootfs-tar "$WORK/rootfs.tar.zst"
img() { # ROOT
  sudo mkdir -p "$1/images/autocloud"
  sudo cp "$WORK/bundle/images/autocloud/vmlinux" "$1/images/autocloud/"
  zstd -q -dc "$WORK/bundle/images/autocloud/rootfs.ext4.zst" | sudo tee "$1/images/autocloud/rootfs.ext4" >/dev/null
}

echo "== store: MinIO on 127.0.0.1:9000 (local stand-in, not R2)"
key="bench$(head -c6 /dev/urandom | od -An -tx1 | tr -d ' \n')"; sec="$(head -c18 /dev/urandom | od -An -tx1 | tr -d ' \n')"
docker run -d --name "$ctr" --network host -e MINIO_ROOT_USER="$key" -e MINIO_ROOT_PASSWORD="$sec" \
  minio/minio server "$WORK/minio-unused" --address 127.0.0.1:9000 >/dev/null
for _ in $(seq 60); do curl -fs http://127.0.0.1:9000/minio/health/live >/dev/null && break; sleep 1; done
docker run --rm --network host --entrypoint sh minio/mc -c \
  "mc alias set l http://127.0.0.1:9000 $key $sec >/dev/null && mc mb -q l/vmd-bench" >/dev/null
umask 077
printf 'S3_ENDPOINT=http://127.0.0.1:9000\nS3_REGION=us-east-1\nR2_BUCKET=vmd-bench\nR2_ACCESS_KEY_ID=%s\nR2_SECRET_ACCESS_KEY=%s\nR2_PREFIX=vmd\n' \
  "$key" "$sec" > "$WORK/r2.env"
head -c24 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$WORK/token"
umask 022

daemon() { # ROOT LOG
  img "$1"
  sudo "$bins/cmux-vmd" --listen 127.0.0.1:7070 --token-file "$WORK/token" --root "$1" \
    --firecracker "$WORK/bundle/bin/firecracker" --image autocloud --r2-env "$WORK/r2.env" >"$2" 2>&1 &
  pid=$!
  for _ in $(seq 120); do curl -fs http://127.0.0.1:7070/healthz >/dev/null && return 0; sleep 1; done
  tail -40 "$2"; echo "daemon did not come up"; return 1
}
stop() { sudo kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; pid=""; }

echo "== host A: push"
daemon "$WORK/rootA" "$OUT/daemon-a.log"
python3 "$here/cold_bench.py" push --api http://127.0.0.1:7070 --token-file "$WORK/token" \
  --n "$N" --mem-mib "$MEM_MIB" --dirty-mib "$DIRTY_MIB" | tee "$OUT/a.json"
stop
sudo rm -rf "$WORK/rootA"

echo "== host B (fresh root, only the store survives): restore"
daemon "$WORK/rootB" "$OUT/daemon-b.log"
python3 "$here/cold_bench.py" restore --api http://127.0.0.1:7070 --token-file "$WORK/token" \
  --from "$OUT/a.json" | tee "$OUT/b.json"
stop
sudo rm -rf "$WORK/rootB"
echo "COLD_BENCH_DONE store=local-stand-in(minio)"
