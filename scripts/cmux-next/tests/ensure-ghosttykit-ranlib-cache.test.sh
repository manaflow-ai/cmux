#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Verifies scripts/ensure-ghosttykit.sh caches ranlib index refreshes by
# (ranlib tool stat, libghostty.a stat):
#   1. First run refreshes libghostty.a via ranlib and records .ranlib-stamp.
#   2. Warm rerun skips ranlib completely and preserves libghostty.a mtime.
#   3. Updating libghostty.a or swapping the ranlib binary invalidates the stamp
#      and refreshes the archive index once again.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { printf 'FAIL: %s\n%s\n' "$1" "${2:-}" >&2; exit 1; }

mtime_of() {
  python3 -c 'import os, sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$1"
}

proj="$TMP/proj"
mkdir -p "$proj/scripts" "$proj/ghostty/include" "$proj/ghostty/macos/GhosttyKit.xcframework/macos-arm64_x86_64" "$TMP/bin" "$TMP/cache"
cp "$ROOT/scripts/ensure-ghosttykit.sh" "$ROOT/scripts/ghostty-zig-version.sh" "$proj/scripts/"
printf '#include "ghostty/include/ghostty.h"\n' > "$proj/ghostty.h"
printf '/* ghostty */\n' > "$proj/ghostty/include/ghostty.h"
printf 'fake-archive-v1\n' > "$proj/ghostty/macos/GhosttyKit.xcframework/macos-arm64_x86_64/libghostty.a"

git -C "$proj/ghostty" init -q
git -C "$proj/ghostty" config user.name test
git -C "$proj/ghostty" config user.email test@example.com
printf 'macos/GhosttyKit.xcframework\n' > "$proj/ghostty/.gitignore"
git -C "$proj/ghostty" add include/ghostty.h .gitignore
git -C "$proj/ghostty" commit -q -m init
sha="$(git -C "$proj/ghostty" rev-parse HEAD)"
key="${sha}-crashsubdir-cmux-crash-sentry-off-noi18n-v2"
printf '%s\n' "$key" > "$proj/ghostty/macos/GhosttyKit.xcframework/.ghostty_state_key"

cat > "$TMP/bin/fake-ranlib" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'ranlib %s\n' "$1" >> "${RANLIB_LOG:?}"
printf 'indexed' >> "$1"
SH
cat > "$TMP/bin/xcrun" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == --find && "${2:-}" == ranlib ]]; then
  echo "${FAKE_RANLIB_BIN:?}"
  exit 0
fi
exit 1
SH
chmod +x "$TMP/bin/fake-ranlib" "$TMP/bin/xcrun"

run_ensure() {
  env PATH="$TMP/bin:$PATH" \
    CMUX_GHOSTTYKIT_CACHE_DIR="$TMP/cache" \
    FAKE_RANLIB_BIN="$TMP/bin/fake-ranlib" \
    RANLIB_LOG="$TMP/ranlib.log" \
    bash "$proj/scripts/ensure-ghosttykit.sh"
}

# Run 1: seeds cache and runs ranlib once.
: > "$TMP/ranlib.log"
out1="$(run_ensure 2>&1)" || fail "run 1 failed" "$out1"
[[ "$(wc -l < "$TMP/ranlib.log" | tr -d ' ')" == "1" ]] || fail "run 1 expected 1 ranlib call" "$(cat "$TMP/ranlib.log")"
archive="$TMP/cache/$key/GhosttyKit.xcframework/macos-arm64_x86_64/libghostty.a"
[[ -f "$archive" ]] || fail "cached archive missing"
m1="$(mtime_of "$archive")"

# Run 2 (warm): skips ranlib and preserves libghostty.a mtime.
sleep 1
out2="$(run_ensure 2>&1)" || fail "run 2 failed" "$out2"
grep -q "Reusing indexed libghostty archive" < <(printf '%s\n' "$out2") || fail "run 2 did not reuse ranlib stamp" "$out2"
[[ "$(wc -l < "$TMP/ranlib.log" | tr -d ' ')" == "1" ]] || fail "warm run invoked ranlib again" "$(cat "$TMP/ranlib.log")"
[[ "$(mtime_of "$archive")" == "$m1" ]] || fail "warm run mutated libghostty.a mtime"

# Run 3: replacing libghostty.a invalidates the stamp and runs ranlib once more.
printf 'fake-archive-v2-longer\n' > "$archive"
out3="$(run_ensure 2>&1)" || fail "run 3 failed" "$out3"
[[ "$(wc -l < "$TMP/ranlib.log" | tr -d ' ')" == "2" ]] || fail "archive change did not re-run ranlib" "$(cat "$TMP/ranlib.log")"

# Run 4: changing the ranlib binary itself invalidates the stamp and runs ranlib once more.
cp "$TMP/bin/fake-ranlib" "$TMP/bin/fake-ranlib-v2"
chmod +x "$TMP/bin/fake-ranlib-v2"
out4="$(env PATH="$TMP/bin:$PATH" CMUX_GHOSTTYKIT_CACHE_DIR="$TMP/cache" \
  FAKE_RANLIB_BIN="$TMP/bin/fake-ranlib-v2" RANLIB_LOG="$TMP/ranlib.log" \
  bash "$proj/scripts/ensure-ghosttykit.sh" 2>&1)" || fail "run 4 failed" "$out4"
[[ "$(wc -l < "$TMP/ranlib.log" | tr -d ' ')" == "3" ]] || fail "ranlib tool change did not re-run ranlib" "$(cat "$TMP/ranlib.log")"

echo "PASS: ensure-ghosttykit ranlib cache"
