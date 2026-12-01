#!/usr/bin/env bash
# Builds cmux-rd's mac marker (cmux-tui/crates/cmux-rd-host/scripts/mac-marker) and runs it a few seconds per
# present path, --tick (a count each refresh) with and without --metal, on a Mac with a display. A CI step:
#   cmux-ci run --class exclusive --measurement --label measure --display --script scripts/measure/mac-marker-metal-smoke.sh --ref <sha> --timeout 300
# Prints `MMS ...` lines: each path's present line and how many refreshes had no drawable. Exit 0 when --metal says
# `present metal` and stayed up, 1 when not, 3 when it did not build.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
work="$(mktemp -d "${TMPDIR:-/tmp}/mac-marker-metal-smoke.XXXXXX")"
trap 'rm -rf "$work"' EXIT
echo "MMS host macOS $(sw_vers -productVersion) session $(launchctl managername)"
xcrun swiftc -O -o "$work/marker" cmux-tui/crates/cmux-rd-host/scripts/mac-marker/main.swift 2>"$work/swiftc.log" \
  || { cat "$work/swiftc.log" >&2; exit 3; }
caffeinate -u -t 10 >/dev/null 2>&1 || true
status=0
for path in metal appkit; do
  flags=(--tick)
  [ "$path" = metal ] && flags+=(--metal)
  "$work/marker" "${flags[@]}" 2>"$work/$path.log" &
  pid=$!
  # Up for 4 s: the marker exits at once when it has no display or (with --metal) no Metal device.
  caffeinate -i -t 4 >/dev/null 2>&1
  alive=no
  kill -0 "$pid" 2>/dev/null && alive=yes
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  echo "MMS path=$path alive=$alive present=\"$(grep -m1 '^present ' "$work/$path.log")\" refresh=\"$(grep -m1 '^refresh-hz' "$work/$path.log")\" no_drawable=$(grep -c 'no drawable' "$work/$path.log")"
  grep -E '^marker: (no|--metal)' "$work/$path.log" || true
  if [ "$path" = metal ]; then
    [ "$alive" = yes ] && grep -q '^present metal' "$work/$path.log" || status=1
  fi
done
exit $status
