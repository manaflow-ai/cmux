#!/usr/bin/env bash
# Publishes one smoked cmux VM image snapshot as a compressed qcow2 with its sha256 (RFD 0100 step 6), the second
# format beside the Freestyle snapshot chain. Both cloud-vm-image-bake.yml (input qcow2) and cloud-vm-image-roll.yml
# (every rolled image, in a job beside promote) run it.
#
#   SNAPSHOT=sh-... TAG=ci-<run>-<attempt> OUT_DIR=dir FREESTYLE_API_KEY=... \
#   AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=... R2_ENDPOINT=https://<acct>.r2.cloudflarestorage.com \
#   R2_BUCKET=cmux-fleet-artifacts scripts/ci/vm-image-qcow2-publish.sh
#
# One VM booted from SNAPSHOT tars its root filesystem to R2 through a presigned PUT (qcow2-export.ts; the guest never
# holds the R2 key). This runner downloads it, checks its sha256, builds the qcow2 (vm-image-qcow2.sh) and uploads
# cmux-vm-image/TAG/cmux-vm-TAG.qcow2 and .qcow2.sha256 to the private bucket (no r2.dev, no custom domain): a host
# fetches them with presigned GET URLs. Writes OUT_DIR/qcow2.json and a summary line. The export VM is recorded in
# OUT_DIR/resources.tsv; the caller's cleanup (images/cmux-vm/cleanup.ts --ledger) deletes it if this dies.
# No R2 credentials: a warning and exit 0, nothing exported.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
: "${SNAPSHOT:?SNAPSHOT (sh-...) is required}" "${TAG:?TAG is required}" "${OUT_DIR:?OUT_DIR is required}"
: "${R2_BUCKET:=cmux-fleet-artifacts}"
# R2_PRESIGNED_URLS: instead of a key, a JSON object of presigned URLs by "NAME METHOD" for exactly the objects below
# (cloud-vm-image-roll.yml's qcow2-grant job mints an expiring write token in billing-e2e and presigns them, because
# no key this job's environment holds can write cmux-fleet-artifacts).
if [ -z "${R2_PRESIGNED_URLS:-}" ] && { [ -z "${AWS_ACCESS_KEY_ID:-}" ] || [ -z "${AWS_SECRET_ACCESS_KEY:-}" ] || [ -z "${R2_ENDPOINT:-}" ]; }; then
  echo "::warning title=qcow2 export::no R2 credentials in this run; nothing exported"
  exit 0
fi
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

missing=""
for t in qemu-img mkfs.ext4 fakeroot zstd; do command -v "$t" >/dev/null || missing=1; done
if [ -n "$missing" ]; then
  # A pool runner's package lists can be stale or empty: refresh them before the install.
  sudo -n apt-get update -qq >/dev/null
  sudo -n DEBIAN_FRONTEND=noninteractive apt-get install -y -qq qemu-utils e2fsprogs fakeroot zstd >/dev/null
fi

prefix="cmux-vm-image/$TAG"

# A stalled R2 body transfer held a self-hosted runner until the 180-minute job timeout in four consecutive exports
# on 2026-12-23. Successful 2.7-3.3 GB transfers finish in a few minutes. Bound connection setup, low-throughput
# stalls, each attempt, and the whole process so the export gives the next rolled image a chance within 20 min.
curl_r2() {
  # curl checks --retry-max-time before starting a retry; its final attempt may otherwise run past that clock.
  # The outer deadline bounds the complete curl process, including every attempt and retry delay.
  bash "$root/scripts/ci/timeout.sh" --kill-after=5s "${QCOW2_CURL_TOTAL_TIMEOUT_S:-1200}" \
    curl --connect-timeout "${QCOW2_CURL_CONNECT_TIMEOUT_S:-10}" \
    --max-time "${QCOW2_CURL_MAX_TIME_S:-900}" \
    --speed-limit "${QCOW2_CURL_MIN_BYTES_S:-1048576}" \
    --speed-time "${QCOW2_CURL_SPEED_TIME_S:-60}" \
    --retry "${QCOW2_CURL_RETRIES:-2}" --retry-delay 2 --retry-all-errors \
    --retry-max-time "${QCOW2_CURL_RETRY_MAX_TIME_S:-1200}" "$@"
}

# The rootfs download streams into image construction. Retrying in this pipe would append a second object, so it gets
# the same whole-process and stall bounds with one attempt; the sha check below rejects an incomplete body.
curl_r2_stream() {
  bash "$root/scripts/ci/timeout.sh" --kill-after=5s "${QCOW2_CURL_TOTAL_TIMEOUT_S:-1200}" \
    curl --connect-timeout "${QCOW2_CURL_CONNECT_TIMEOUT_S:-10}" \
    --max-time "${QCOW2_CURL_MAX_TIME_S:-900}" \
    --speed-limit "${QCOW2_CURL_MIN_BYTES_S:-1048576}" \
    --speed-time "${QCOW2_CURL_SPEED_TIME_S:-60}" "$@"
}

presign() {
  if [ -n "${R2_PRESIGNED_URLS:-}" ]; then
    jq -er --arg k "$1 $2" '.[$k] // error("no presigned URL for \($k)")' < <(printf '%s\n' "$R2_PRESIGNED_URLS")
  else
    python3 "$root/scripts/ci/r2-presign.py" --endpoint-url "$R2_ENDPOINT" --bucket "$R2_BUCKET" --key "$prefix/$1" --method "$2" --expires 7200
  fi
}

# Probe the key first, from this runner: a key that cannot write this bucket fails here in seconds, with R2's reason,
# not after the export VM has spent minutes on the tarball (roll 45690843632: 403 on the guest's PUT).
probe="$(mktemp)"; printf probe > "$probe"
probe_code="$(curl_r2 -sS -T "$probe" -o "$probe.out" -w '%{http_code}' "$(presign probe PUT)" || echo curl-failed)"
case "$probe_code" in
  2??) ;;
  *) echo "::error title=qcow2 export::R2 probe PUT to $R2_BUCKET/$prefix/probe returned $probe_code: $(head -c 600 "$probe.out" 2>/dev/null)"; rm -f "$probe" "$probe.out"; exit 1;;
esac
rm -f "$probe" "$probe.out"

(cd "$root/web" && QCOW2_ROOTFS_PUT_URL="$(presign rootfs.tar.zst PUT)" \
  bun ../images/cmux-vm/qcow2-export.ts --snapshot "$SNAPSHOT" --tag "$TAG" --out-dir "$OUT_DIR") | tee "$OUT_DIR/qcow2-export.out"
read -r _ tar_sha _ < <(grep '^ROOTFS_TAR ' "$OUT_DIR/qcow2-export.out" | tail -1)

# QCOW2_SKIP=1: the rootfs tarball is the whole export (a host builds its ext4 from it); the qcow2 build, over an hour on a pool runner, is skipped.
if [ "${QCOW2_SKIP:-0}" = 1 ]; then
  jq -n --arg tag "$TAG" --arg snapshot "$SNAPSHOT" --arg bucket "$R2_BUCKET" --arg rootfs "$prefix/rootfs.tar.zst" \
    --arg rootfs_sha256 "$tar_sha" '{tag: $tag, snapshot_id: $snapshot, bucket: $bucket, qcow2: null, rootfs_tar: {key: $rootfs, sha256: $rootfs_sha256}}' \
    > "$OUT_DIR/qcow2.json"
  cat "$OUT_DIR/qcow2.json"
  [ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "- rootfs only: \`$R2_BUCKET/$prefix/rootfs.tar.zst\`, sha256 \`$tar_sha\`, from snapshot \`$SNAPSHOT\`" >> "$GITHUB_STEP_SUMMARY"
  exit 0
fi

work="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/qcow2-$TAG"
mkdir -p "$work"
trap 'rm -rf "$work"' EXIT
name="cmux-vm-$TAG.qcow2"
# The tarball streams from R2 straight into the unpack, hashed on the way: no staged copy on the runner's disk
# (run 48832713518: curl 23, a full disk, six times while staging the 2.65 GB tarball). No curl --retry inside
# the pipe (a retry would append a second copy to the stream); a bad stream fails the sha check before upload.
df -h "$work" | tail -1
get_url="$(presign rootfs.tar.zst GET)"
curl_r2_stream -fsS "$get_url" | tee >(sha256sum | cut -d" " -f1 > "$work/rootfs.sha256") \
  | bash "$root/scripts/ci/vm-image-qcow2.sh" --rootfs-tar - --decompress zst --out "$work/$name" | tee -a "$OUT_DIR/qcow2-export.out"
wait $! 2>/dev/null || true
got_sha="$(cat "$work/rootfs.sha256")"
[ "$got_sha" = "$tar_sha" ] || { echo "::error title=qcow2 export::rootfs.tar.zst streamed from R2 has sha256 $got_sha, the export wrote $tar_sha"; exit 1; }
curl_r2 -fsS -T "$work/$name" "$(presign "$name" PUT)"
curl_r2 -fsS -T "$work/$name.sha256" "$(presign "$name.sha256" PUT)"
cp "$work/$name.sha256" "$OUT_DIR/"
read -r _ _ digest bytes < <(grep '^QCOW2 ' "$OUT_DIR/qcow2-export.out" | tail -1)
jq -n --arg tag "$TAG" --arg snapshot "$SNAPSHOT" --arg bucket "$R2_BUCKET" --arg key "$prefix/$name" \
  --arg sha256 "$digest" --argjson bytes "$bytes" --arg rootfs "$prefix/rootfs.tar.zst" --arg rootfs_sha256 "$tar_sha" \
  '{tag: $tag, snapshot_id: $snapshot, bucket: $bucket, qcow2: {key: $key, sha256_key: ($key + ".sha256"), sha256: $sha256, bytes: $bytes}, rootfs_tar: {key: $rootfs, sha256: $rootfs_sha256}}' \
  > "$OUT_DIR/qcow2.json"
cat "$OUT_DIR/qcow2.json"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### qcow2 image"
    echo "- \`$R2_BUCKET/$prefix/$name\` (private; fetch with a presigned GET), $bytes bytes, sha256 \`$digest\`, from snapshot \`$SNAPSHOT\`"
  } >> "$GITHUB_STEP_SUMMARY"
fi
