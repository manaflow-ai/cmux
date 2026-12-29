#!/usr/bin/env bash
# r2-cache.sh restore with CMUX_HOST_OBJECT_CACHE: the host's object store downloads each object once per host
# and serves every later restore on the box from disk. Leo: "we can just... own the commodity too".
# A fake curl serves the bucket and counts downloads.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../r2-cache.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/bucket" "$tmp/src/deps" "$tmp/store"
cat > "$tmp/bin/curl" <<'FAKE'
#!/usr/bin/env bash
# Serves "$FAKE_BUCKET/<last path segment>" for -o; anything else is a miss (curl --fail's 22).
out="" url="" is_head=0
while (($#)); do
  case "$1" in
    -o) out="$2"; shift ;;
    --head|-I|-*I*) is_head=1 ;;
    --retry|--retry-delay|--connect-timeout|--max-time|--speed-limit|--speed-time|-H|-w|--dump-header|-X) shift ;;
    -*) ;;
    *) url="$1" ;;
  esac
  shift
done
[[ "$is_head" == 1 ]] && exit 22
echo "$url" >> "$FAKE_COUNT"
[[ -n "${FAKE_CURL_DELAY:-}" ]] && sleep "$FAKE_CURL_DELAY"
f="$FAKE_BUCKET/${url##*/}"
[[ -n "$out" && -f "$f" ]] || exit 22
cp "$f" "$out"
FAKE
chmod +x "$tmp/bin/curl"

export PATH="$tmp/bin:$PATH" FAKE_BUCKET="$tmp/bucket" FAKE_COUNT="$tmp/count" RUNNER_OS=Linux RUNNER_ARCH=X64
export CI_CACHE_R2_PUBLIC_URL=https://pub.example CMUX_LAN_CACHE_SOCKET="$tmp/no-socket"
# A metal runner exports the store on its host (CMUX_HOST_OBJECT_CACHE): case 1 is the unset one, so the test unsets it
# and sets its own from case 2 (run 47611179695 on #75305: "the store ran without CMUX_HOST_OBJECT_CACHE").
unset GITHUB_OUTPUT CMUX_HOST_OBJECT_CACHE CMUX_HOST_OBJECT_CACHE_MAX_GIB || true

downloads() { grep -c "/$1" "$FAKE_COUNT" 2>/dev/null || true; }
fail() { echo "FAIL: $*"; exit 1; }

head -c 100000 /dev/urandom > "$tmp/src/deps/libserde.rmeta"
tar -czf "$tmp/bucket/k1.tar.gz" -C "$tmp/src" .
stored="$tmp/store/pub.example/v1/Linux-X64/objects/k1.tar.gz"

# 1. Unset: no store, a plain download each time.
bash "$script" restore "$tmp/t0" k1 > "$tmp/out0" 2>&1 || { cat "$tmp/out0"; fail "restore without a store"; }
grep -q 'r2-cache: restored k1' "$tmp/out0" || { cat "$tmp/out0"; fail "restore without a store"; }
! grep -q 'host store' "$tmp/out0" || fail "the store ran without CMUX_HOST_OBJECT_CACHE"
[[ -z "$(ls -A "$tmp/store")" ]] || fail "the store was written without CMUX_HOST_OBJECT_CACHE"
: > "$FAKE_COUNT"

export CMUX_HOST_OBJECT_CACHE="$tmp/store"
# 2. The first restore fills the store, the second reads it without a download.
bash "$script" restore "$tmp/t1" k1 > "$tmp/out1" 2>&1
grep -q 'host store filled k1.tar.gz' "$tmp/out1" || { cat "$tmp/out1"; fail "fill"; }
[[ -s "$stored" ]] || { find "$tmp/store"; fail "no stored object at $stored"; }
bash "$script" restore "$tmp/t2" k1 > "$tmp/out2" 2>&1
grep -q 'host store hit k1.tar.gz' "$tmp/out2" || { cat "$tmp/out2"; fail "hit"; }
cmp -s "$tmp/src/deps/libserde.rmeta" "$tmp/t2/deps/libserde.rmeta" || fail "restored bytes differ"
[[ "$(downloads k1.tar.gz)" == 1 ]] || fail "expected 1 download of k1, got $(downloads k1.tar.gz)"
[[ -s "$stored" ]] || fail "the restore consumed the stored object"

# 3. Concurrent fills share one download.
cp "$tmp/bucket/k1.tar.gz" "$tmp/bucket/k3.tar.gz"
pids=()
for i in 1 2 3 4; do
  FAKE_CURL_DELAY=1 bash "$script" restore "$tmp/c$i" k3 > "$tmp/outc$i" 2>&1 & pids+=("$!")
done
for p in "${pids[@]}"; do wait "$p"; done
for i in 1 2 3 4; do
  cmp -s "$tmp/src/deps/libserde.rmeta" "$tmp/c$i/deps/libserde.rmeta" || { cat "$tmp/outc$i"; fail "concurrent restore $i"; }
done
[[ "$(downloads k3.tar.gz)" == 1 ]] || fail "expected 1 download of k3 for 4 restores, got $(downloads k3.tar.gz)"

# 4. A bucket miss is a miss and leaves nothing in the store.
bash "$script" restore "$tmp/t4" nope > "$tmp/out4" 2>&1 || true
! grep -q 'r2-cache: restored' "$tmp/out4" || fail "a missing key restored"
[[ -z "$(find "$tmp/store" -name 'nope.*' ! -name '*.lock')" ]] || { find "$tmp/store"; fail "a miss left a store file"; }

# 5. An empty stored file (a cut-off write) is never served: it is fetched again.
: > "$stored"
bash "$script" restore "$tmp/t5" k1 > "$tmp/out5" 2>&1
grep -q 'host store filled k1.tar.gz' "$tmp/out5" || { cat "$tmp/out5"; fail "empty store file served"; }
cmp -s "$tmp/src/deps/libserde.rmeta" "$tmp/t5/deps/libserde.rmeta" || fail "restore after an empty store file"

# 6. A stored object that will not unpack is dropped, so the next restore fetches it again.
head -c 1000 /dev/urandom > "$stored"
bash "$script" restore "$tmp/t6" k1 > "$tmp/out6" 2>&1 || true
grep -q 'could not unpack k1.tar.gz' "$tmp/out6" || { cat "$tmp/out6"; fail "corrupt store object unpacked"; }
[[ ! -e "$stored" ]] || fail "the corrupt object stayed in the store"
bash "$script" restore "$tmp/t6" k1 > "$tmp/out6b" 2>&1
grep -q 'r2-cache: restored k1' "$tmp/out6b" || { cat "$tmp/out6b"; fail "restore after the drop"; }

# 7. An unusable store (not writable) falls back to the bucket.
chmod 555 "$tmp/store"
if [[ ! -w "$tmp/store" ]]; then
  bash "$script" restore "$tmp/t7" k1 > "$tmp/out7" 2>&1
  grep -q 'r2-cache: restored k1' "$tmp/out7" || { cat "$tmp/out7"; fail "fallback from a read-only store"; }
fi
chmod 755 "$tmp/store"

# 8. The cap prunes least recently used first: a 1 GiB cap and a 1.1 GiB object last used two days ago.
filler="$tmp/store/pub.example/v1/Linux-X64/objects/old.tar.gz"
dd if=/dev/zero of="$filler" bs=1M count=1100 status=none
touch -d '2 days ago' "$filler"
CMUX_HOST_OBJECT_CACHE_MAX_GIB=1 bash "$script" restore "$tmp/t8" k1 > "$tmp/out8" 2>&1
[[ ! -e "$filler" ]] || fail "the cap kept the least recently used object"
[[ -s "$stored" ]] || fail "the cap pruned the object just used"

# 9. save() writes-through to CMUX_HOST_OBJECT_CACHE so the next restore on the same host hits local SSD (0 R2 downloads).
mkdir -p "$tmp/save-bin" "$tmp/r2-bucket" "$tmp/save-src/sub" "$tmp/save-store"
head -c 65536 /dev/urandom > "$tmp/save-src/sub/crate.rmeta"
cat > "$tmp/save-bin/curl" <<'SAVEFAKE'
#!/usr/bin/env bash
out="" dump="" upload="" write_fmt="" is_head=0 url="" if_none_match=0
while (($#)); do
  case "$1" in
    --config) shift; cat > /dev/null ;;
    -o) out="$2"; shift ;;
    --dump-header) dump="$2"; shift ;;
    -T) upload="$2"; shift ;;
    -w) write_fmt="$2"; shift ;;
    -H) [[ "$2" == If-None-Match:* ]] && if_none_match=1; shift ;;
    --head) is_head=1 ;;
    --aws-sigv4|--retry|--retry-delay|--connect-timeout|--max-time|--speed-limit|--speed-time|-X) shift ;;
    -*) ;;
    *) url="$1" ;;
  esac
  shift
done
key="${url##*/}"
obj="$FAKE_R2_DIR/$key"
if [[ -n "$upload" ]]; then
  if [[ "$if_none_match" == 1 && "${FAKE_FORCE_412:-0}" == 1 ]]; then
    printf "x-amz-meta-generation: 999\r\n" > "${dump:-/dev/null}"
    [[ -n "$write_fmt" ]] && printf "412"
    exit 0
  fi
  cp "$upload" "$obj"
  printf "etag: \"e1\"\r\nx-amz-meta-generation: %s\r\n" "${GITHUB_RUN_ID:-100}" > "${dump:-/dev/null}"
  [[ -n "$write_fmt" ]] && printf "200"
  exit 0
fi
if [[ "$is_head" == 1 ]]; then
  if [[ -f "$obj" || "${FAKE_FORCE_412:-0}" == 1 ]]; then
    printf "etag: \"e1\"\r\nx-amz-meta-generation: 999\r\n" > "${dump:-/dev/null}"
    [[ -n "$write_fmt" ]] && printf "200"
  else
    [[ -n "$write_fmt" ]] && printf "404"
  fi
  exit 0
fi
echo "$url" >> "$FAKE_SAVE_GETS"
[[ -n "$out" && -f "$obj" ]] || exit 22
cp "$obj" "$out"
SAVEFAKE
chmod +x "$tmp/save-bin/curl"

save_ext="tar.gz"
command -v zstd >/dev/null 2>&1 && save_ext="tar.zst"
: > "$tmp/save-gets"
(
  export PATH="$tmp/save-bin:$PATH" FAKE_R2_DIR="$tmp/r2-bucket" FAKE_SAVE_GETS="$tmp/save-gets"
  export CI_CACHE_R2_ENDPOINT="https://r2.example" CI_CACHE_R2_BUCKET="bkt"
  export CI_CACHE_R2_PUBLIC_URL="https://pub.example"
  export AWS_ACCESS_KEY_ID="k" AWS_SECRET_ACCESS_KEY="s" GITHUB_RUN_ID="100"
  export CMUX_HOST_OBJECT_CACHE="$tmp/save-store"
  bash "$script" save "$tmp/save-src" k9-wt > "$tmp/out9s" 2>&1 || { cat "$tmp/out9s"; fail "save write-through"; }
  grep -q "r2-cache: host store seeded k9-wt.$save_ext" "$tmp/out9s" || { cat "$tmp/out9s"; fail "expected host store seed on save"; }
  seeded="$tmp/save-store/pub.example/v1/Linux-X64/objects/k9-wt.$save_ext"
  [[ -s "$seeded" ]] || fail "seeded object missing at $seeded"
  bash "$script" restore "$tmp/t9" k9-wt > "$tmp/out9r" 2>&1 || { cat "$tmp/out9r"; fail "restore after save write-through"; }
  grep -q "r2-cache: host store hit k9-wt.$save_ext" "$tmp/out9r" || { cat "$tmp/out9r"; fail "expected host store hit after save"; }
  cmp -s "$tmp/save-src/sub/crate.rmeta" "$tmp/t9/sub/crate.rmeta" || fail "restored bytes differ after save write-through"
  [[ "$(wc -l < "$tmp/save-gets" | tr -d " ")" == 0 ]] || fail "expected 0 R2 downloads after save write-through"

  # 10. A save that loses a 412 race does NOT seed its un-published archive into the host store.
  FAKE_FORCE_412=1 bash "$script" save "$tmp/save-src" k10-race > "$tmp/out10" 2>&1 || true
  [[ ! -e "$tmp/save-store/pub.example/v1/Linux-X64/objects/k10-race.$save_ext" ]] || fail "412 race should not seed host store"

  # 11. Multi-prefix save publishes every dash-terminated pointer concurrently.
  bash "$script" save "$tmp/save-src" alpha-beta-gamma-leaf > "$tmp/out11" 2>&1 || { cat "$tmp/out11"; fail "multi-prefix save"; }
  for pfx in alpha- alpha-beta- alpha-beta-gamma-; do
    [[ -f "$tmp/r2-bucket/$pfx" ]] || fail "missing published pointer $pfx"
    [[ "$(tr -d '[:space:]' < "$tmp/r2-bucket/$pfx")" == "alpha-beta-gamma-leaf" ]] || fail "wrong pointer content for $pfx"
  done
)

echo PASS
