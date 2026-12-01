#!/usr/bin/env bash
# reload.sh's build log: a log at the default name that this account cannot write (another account's, left in the
# sticky /tmp of a shared Mac) must not end the build with "Permission denied" (split-spring step d634d181); reload.sh
# falls back to a per-account name. CMUX_RELOAD_LOG, set by a caller that follows the log, picks the path, and is not
# passed on to a nested reload.sh. Runs the block from reload.sh itself, so an edit to it is what this tests.
set -euo pipefail
cd "$(dirname "$0")/.."
block="$(awk '/^RELOAD_LOG="\$\{CMUX_RELOAD_LOG/,/^unset CMUX_RELOAD_LOG$/' scripts/reload.sh)"
[[ -n "$block" ]] || { echo "FAIL: reload.sh has no CMUX_RELOAD_LOG block" >&2; exit 1; }
if [[ "$(id -u)" == 0 ]]; then echo "SKIP: root writes a read-only file"; exit 0; fi
tmp="$(mktemp -d "${TMPDIR:-/tmp}/cmux-reload-log-test.XXXXXX")"
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
run() {  # run the block with /tmp mapped into $tmp; print the chosen log and whether CMUX_RELOAD_LOG survived
  local b="${block//\/tmp\//$tmp/}"
  (TAG_SLUG=t; eval "$b"; echo "$RELOAD_LOG ${CMUX_RELOAD_LOG-unset}")
}
uid="$(id -u)"
# 1. the default name, writable: used and truncated
echo old > "$tmp/cmux-reload-t.log"
got="$(run 2>/dev/null)"
[[ "$got" == "$tmp/cmux-reload-t.log unset" ]] || { echo "FAIL default: $got" >&2; exit 1; }
[[ ! -s "$tmp/cmux-reload-t.log" ]] || { echo "FAIL default not truncated" >&2; exit 1; }
# 2. the default name, not writable: the per-account name, with a note on stderr
echo other > "$tmp/cmux-reload-t.log"; chmod 444 "$tmp/cmux-reload-t.log"
err="$tmp/err"
got="$(run 2>"$err")"
[[ "$got" == "$tmp/cmux-reload-t-$uid.log unset" ]] || { echo "FAIL fallback: $got" >&2; exit 1; }
grep -q 'not writable' "$err" || { echo "FAIL fallback said nothing" >&2; exit 1; }
[[ "$(cat "$tmp/cmux-reload-t.log")" == other ]] || { echo "FAIL fallback touched the other log" >&2; exit 1; }
# 3. CMUX_RELOAD_LOG picks the path and is not passed on
got="$(CMUX_RELOAD_LOG="$tmp/mine.log" run 2>/dev/null)"
[[ "$got" == "$tmp/mine.log unset" && -f "$tmp/mine.log" ]] || { echo "FAIL CMUX_RELOAD_LOG: $got" >&2; exit 1; }
# 4. every measure script that follows the log hands reload.sh the same path
for f in scripts/measure/split-spring.sh scripts/measure/relaunch-shift.sh scripts/measure/link-order.sh; do
  grep -q 'CMUX_RELOAD_LOG="\$reload_log"' "$f" || { echo "FAIL $f does not pass its followed log" >&2; exit 1; }
  if grep -nE '/tmp/cmux-reload-[^"]*\.log"' "$f" | grep -v 'id -u' | grep -v '^\s*#' | grep -vq ':\s*#'; then
    echo "FAIL $f reads a fixed /tmp/cmux-reload log" >&2; exit 1
  fi
done
echo "PASS: reload.sh log falls back per account and callers follow the path they pass"
