#!/usr/bin/env bash
# Hermetic tests for warm-build caching in:
#   1. scripts/cmux-next/ensure-signed-pinned-asset.sh
#   2. scripts/cmux-next/embed-files-host-dev.sh & scripts/cmux-next/embed-cmux-remote-dev.sh
#   3. scripts/cmux-next/install-cef-credits.sh & scripts/cmux-next/install-cef-license.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cmux-warm-embeds-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

file_mtime_ns() {
  python3 -I - "$1" <<'PY'
import os, sys
print(os.lstat(sys.argv[1]).st_mtime_ns)
PY
}

# =============================================================================
# 1. ensure-signed-pinned-asset.sh: verified stamp fast-path + tamper self-heal
# =============================================================================
test_ensure_signed_pinned_asset() {
  local base="$WORK/spa"
  local cache="$base/cache"
  local pin="$base/pin.json"
  local nohash="$base/nohash"
  mkdir -p "$cache" "$nohash"

  local payload="fake-signed-pinned-asset-zip-bytes"
  local sha
  sha="$(python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$payload")"
  cat > "$pin" <<EOF
{
  "asset": "helper.zip",
  "sha256": "$sha",
  "r2_bucket": "b",
  "r2_key": "k"
}
EOF
  local dest="$cache/$sha/helper.zip"
  mkdir -p "$(dirname "$dest")"
  printf '%s' "$payload" > "$dest"

  # 1st run verifies sha256 and writes $dest.verified.
  local got1
  got1="$(CMUX_CUA_ASSET_CACHE_DIR="$cache" CMUX_CUA_ASSET_NO_STORE=1 \
    "$ROOT/scripts/cmux-next/ensure-signed-pinned-asset.sh" "$pin")"
  [[ "$got1" == "$dest" ]] || fail "unexpected dest: $got1"
  [[ -f "$dest.verified" ]] || fail "expected $dest.verified"

  # 2nd run must hit $dest.verified with ZERO shasum/sha256sum calls.
  cat > "$nohash/shasum" <<'STUB'
#!/bin/sh
echo "shasum must not run on warm verified hit" >&2
exit 99
STUB
  cp "$nohash/shasum" "$nohash/sha256sum"
  chmod 755 "$nohash/shasum" "$nohash/sha256sum"
  local got2
  got2="$(PATH="$nohash:$PATH" CMUX_CUA_ASSET_CACHE_DIR="$cache" CMUX_CUA_ASSET_NO_STORE=1 \
    "$ROOT/scripts/cmux-next/ensure-signed-pinned-asset.sh" "$pin")"
  [[ "$got2" == "$dest" ]] || fail "warm hit returned wrong dest: $got2"

  # Tampered bytes under --allow-no-source must emit note:, delete $dest + .verified, exit 3.
  printf '%s' "tampered" > "$dest"
  local rc=0 tamper_out=""
  tamper_out="$(CMUX_CUA_ASSET_CACHE_DIR="$cache" CMUX_CUA_ASSET_NO_STORE=1 \
    CMUX_CEF_R2_ENV_FILE="$base/nonexistent.env" \
    "$ROOT/scripts/cmux-next/ensure-signed-pinned-asset.sh" "$pin" --allow-no-source 2>&1)" || rc=$?
  [[ "$rc" == "3" ]] || fail "expected exit 3 under --allow-no-source, got $rc: $tamper_out"
  grep -q "note: cached .* is damaged" < <(printf '%s\n' "$tamper_out") || fail "expected note: damaged: $tamper_out"
  [[ ! -e "$dest" && ! -e "$dest.verified" ]] || fail "damaged file and stamp must be removed"

  # Symlink at $dest must be rejected and removed.
  printf '%s' "$payload" > "$base/real.zip"
  ln -s "$base/real.zip" "$dest"
  rc=0
  local sym_out=""
  sym_out="$(CMUX_CUA_ASSET_CACHE_DIR="$cache" CMUX_CUA_ASSET_NO_STORE=1 \
    CMUX_CEF_R2_ENV_FILE="$base/nonexistent.env" \
    "$ROOT/scripts/cmux-next/ensure-signed-pinned-asset.sh" "$pin" 2>&1)" || rc=$?
  [[ "$rc" != "0" ]] || fail "symlinked cached asset must be rejected"
  grep -q "warning: cached .* is damaged" < <(printf '%s\n' "$sym_out") || fail "missing symlink warning: $sym_out"
  [[ ! -L "$dest" ]] || fail "symlink must be removed"
}

# =============================================================================
# 2. embed-files-host-dev.sh: warm skip (0 shasum, 0 codesign) + invalidation
# =============================================================================
test_embed_files_host_warm() {
  local base="$WORK/efh"
  local scripts="$base/scripts"
  local cache="$base/cache"
  local build="$base/build"
  local temp="$base/temp"
  local bin="$base/bin"
  local calls="$base/calls.log"
  mkdir -p "$scripts" "$cache" "$build/cmux DEV.app/Contents" "$temp" "$bin"
  : > "$calls"

  cp "$ROOT/scripts/cmux-next/embed-files-host-dev.sh" "$scripts/"
  cp "$ROOT/scripts/cmux-next/ensure-signed-pinned-asset.sh" "$scripts/"
  local payload="synthetic-files-host-zip"
  local sha
  sha="$(python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$payload")"
  cat > "$scripts/files-host-dev.pin.json" <<EOF
{"asset": "files-host.zip", "sha256": "$sha"}
EOF
  mkdir -p "$cache/$sha"
  printf '%s' "$payload" > "$cache/$sha/files-host.zip"

  cat > "$bin/ditto" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "ditto $*" >> "${TEST_CALLS:?}"
dest_lib="$4"
app="$dest_lib/cmux Files (dev).app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/_CodeSignature"
printf '<plist/>\n' > "$app/Contents/Info.plist"
printf '<plist/>\n' > "$app/Contents/_CodeSignature/CodeResources"
printf 'res-v1\n' > "$app/Contents/Resources/config.txt"
printf '#!/bin/sh\necho files-host\n' > "$app/Contents/MacOS/cmux-files-host"
chmod 755 "$app/Contents/MacOS/cmux-files-host"
STUB
  cat > "$bin/codesign" <<'STUB'
#!/usr/bin/env bash
echo "codesign $*" >> "${TEST_CALLS:?}"
[[ "${TEST_FAIL_CODESIGN:-0}" == "0" ]] || exit 88
exit 0
STUB
  chmod 755 "$bin/ditto" "$bin/codesign"

  run_embed() {
    PATH="$1:$PATH" TEST_CALLS="$calls" \
      CMUX_CUA_ASSET_CACHE_DIR="$cache" CMUX_CUA_ASSET_NO_STORE=1 \
      TARGET_BUILD_DIR="$build" TARGET_TEMP_DIR="$temp" \
      WRAPPER_NAME="cmux DEV.app" CONFIGURATION="Debug" \
      PRODUCT_BUNDLE_IDENTIFIER="com.cmuxterm.app.debug" ARCHS="arm64" \
      "$scripts/embed-files-host-dev.sh"
  }

  # 1st run extracts, verifies codesign, writes 2-token stamp.
  local out1
  out1="$(run_embed "$bin" 2>&1)"
  grep -q "embedded cmux Files (dev) sha256 $sha" < <(printf '%s\n' "$out1") || fail "1st run failed: $out1"
  grep -q "^ditto " "$calls" || fail "1st run did not extract"
  grep -q "^codesign " "$calls" || fail "1st run did not verify codesign"

  # 2nd warm run must skip ditto, codesign, AND shasum/sha256sum!
  local strict_bin="$base/strict-bin"
  mkdir -p "$strict_bin"
  for tool in ditto codesign shasum sha256sum; do
    cat > "$strict_bin/$tool" <<EOF
#!/bin/sh
echo "$tool must not run on warm embed hit" >&2
exit 97
EOF
    chmod 755 "$strict_bin/$tool"
  done
  : > "$calls"
  local out2
  out2="$(run_embed "$strict_bin" 2>&1)"
  grep -q "already embedded ($sha)" < <(printf '%s\n' "$out2") || fail "warm run missed: $out2"

  # Legacy 1-token stamp must verify codesign and upgrade stamp to 2 tokens.
  printf '%s\n' "$sha" > "$temp/embed-files-host-dev.stamp"
  : > "$calls"
  local out3
  out3="$(run_embed "$bin" 2>&1)"
  grep -q "already embedded ($sha)" < <(printf '%s\n' "$out3") || fail "legacy stamp failed: $out3"
  grep -q "^codesign --verify --strict " "$calls" || fail "legacy stamp did not verify codesign"
  [[ ! "$(grep -c '^ditto ' "$calls" || true)" -gt 0 ]] || fail "legacy stamp needlessly re-extracted"
  # Upgraded stamp now hits warm path without codesign!
  local out4
  out4="$(run_embed "$strict_bin" 2>&1)"
  grep -q "already embedded ($sha)" < <(printf '%s\n' "$out4") || fail "upgraded stamp missed: $out4"

  # Tampering with embedded executable must invalidate warm stamp and re-extract.
  printf 'corrupted\n' >> "$build/cmux DEV.app/Contents/Library/cmux Files (dev).app/Contents/MacOS/cmux-files-host"
  : > "$calls"
  local out5
  out5="$(run_embed "$bin" 2>&1)"
  grep -q "embedded cmux Files (dev) sha256 $sha" < <(printf '%s\n' "$out5") || fail "tamper did not re-embed: $out5"
  grep -q "^ditto " "$calls" || fail "tamper did not re-extract"

  # Tampering with Contents/Resources/ (or adding an unsealed file under Contents/) must also invalidate.
  printf 'tampered-resource\n' >> "$build/cmux DEV.app/Contents/Library/cmux Files (dev).app/Contents/Resources/config.txt"
  : > "$calls"
  local out6
  out6="$(run_embed "$bin" 2>&1)"
  grep -q "embedded cmux Files (dev) sha256 $sha" < <(printf '%s\n' "$out6") || fail "resource tamper did not re-embed: $out6"
  grep -q "^ditto " "$calls" || fail "resource tamper did not re-extract"

  printf 'stray\n' > "$build/cmux DEV.app/Contents/Library/cmux Files (dev).app/Contents/stray.txt"
  : > "$calls"
  local out7
  out7="$(run_embed "$bin" 2>&1)"
  grep -q "embedded cmux Files (dev) sha256 $sha" < <(printf '%s\n' "$out7") || fail "stray Contents file did not re-embed: $out7"
  grep -q "^ditto " "$calls" || fail "stray Contents file did not re-extract"
}

# =============================================================================
# 3. install-cef-credits.sh & install-cef-license.sh: cached gz + mtime reuse
# =============================================================================
test_cef_credits_and_license() {
  local base="$WORK/cef"
  local dist="$base/dist"
  local res="$base/res"
  local cache="$base/credits-cache"
  local nogzip="$base/nogzip"
  mkdir -p "$dist" "$res" "$cache" "$nogzip"
  printf '<html><body>credits v1</body></html>\n' > "$dist/CREDITS.html"
  printf 'BSD license v1\n' > "$dist/LICENSE.txt"

  # 1st run compresses & populates cache.
  CMUX_CEF_CREDITS_CACHE_DIR="$cache" \
    "$ROOT/scripts/cmux-next/install-cef-credits.sh" "$dist" "$res" 154.0.8037.58
  [[ -f "$res/CREDITS.html.gz" ]] || fail "missing CREDITS.html.gz"
  "$ROOT/scripts/cmux-next/install-cef-license.sh" "$dist" "$res"
  [[ -f "$res/LICENSE.txt" ]] || fail "missing LICENSE.txt"

  # 2nd run must hit credits cache without re-compressing (only gzip -t verification allowed) AND preserve both mtimes.
  local real_gzip
  real_gzip="$(command -v gzip)"
  cat > "$nogzip/gzip" <<STUB
#!/bin/sh
if [ "\${1:-}" = "-t" ]; then
  exec "$real_gzip" "\$@"
fi
echo "gzip compression must not run on warm credits cache hit: \$*" >&2
exit 96
STUB
  cat > "$nogzip/gunzip" <<'STUB'
#!/bin/sh
echo "gunzip must not run on warm credits cache hit" >&2
exit 96
STUB
  chmod 755 "$nogzip/gzip" "$nogzip/gunzip"

  local m_cred_before m_lic_before m_cred_after m_lic_after
  m_cred_before="$(file_mtime_ns "$res/CREDITS.html.gz")"
  m_lic_before="$(file_mtime_ns "$res/LICENSE.txt")"
  printf 'stale plain\n' > "$res/CREDITS.html"
  PATH="$nogzip:$PATH" CMUX_CEF_CREDITS_CACHE_DIR="$cache" \
    "$ROOT/scripts/cmux-next/install-cef-credits.sh" "$dist" "$res" 154.0.8037.58
  "$ROOT/scripts/cmux-next/install-cef-license.sh" "$dist" "$res"
  [[ ! -e "$res/CREDITS.html" ]] || fail "plain CREDITS.html must still be removed on cache hit"
  m_cred_after="$(file_mtime_ns "$res/CREDITS.html.gz")"
  m_lic_after="$(file_mtime_ns "$res/LICENSE.txt")"
  [[ "$m_cred_before" == "$m_cred_after" ]] || fail "warm install-cef-credits.sh clobbered mtime"
  [[ "$m_lic_before" == "$m_lic_after" ]] || fail "warm install-cef-license.sh clobbered mtime"

  # Corrupt cached .gz must be detected via gzip -t, removed, and self-healed.
  local cached_gz
  for cached_gz in "$cache"/*.gz; do
    printf 'not-valid-gzip-data' > "$cached_gz"
  done
  rm -f "$res/CREDITS.html.gz"
  CMUX_CEF_CREDITS_CACHE_DIR="$cache" \
    "$ROOT/scripts/cmux-next/install-cef-credits.sh" "$dist" "$res" 154.0.8037.58
  gzip -t "$res/CREDITS.html.gz" || fail "corrupt cache self-heal did not produce valid gzip"
  grep -q "credits v1" < <(gunzip -c "$res/CREDITS.html.gz") || fail "self-healed credits content mismatch"
}

test_ensure_signed_pinned_asset
test_embed_files_host_warm
test_cef_credits_and_license
echo "PASS: warm embeds and CEF notices tests"
