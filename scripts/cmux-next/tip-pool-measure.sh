#!/usr/bin/env bash
# Measure the `cmux app try tip` pool on this Mac: fill a pool of 2 copies, take 20 leases (each dropped and
# reset by a keeper pass), then print `--status --json` (lease p95, staleness, no-relaunch streak).
#   scripts/cmux-next/tip-pool-measure.sh [LEASES]
# With no current /Applications/cmux NIGHTLY.app, the newest nightly is unpacked into the work dir and named
# with CMUX_TIP_POOL_FROM. The copies it made are stopped at the end.
set -euo pipefail
leases="${1:-20}"
repo="$(git rev-parse --show-toplevel)"
cd "$repo"
work="$(mktemp -d "${TMPDIR:-/tmp}/tip-pool-measure.XXXXXX")"
echo "host=$(hostname -s) work=$work head=$(git rev-parse --short HEAD)"

(cd cmux-tui && cargo build -q -p cmux-tui --bin cmux-tui)
cli="$repo/cmux-tui/target/debug/cmux-tui"

nightly="/Applications/cmux NIGHTLY.app"
if [[ ! -f "$nightly/Contents/Info.plist" || -n "$(find "$nightly/Contents/Info.plist" -mtime +7 2>/dev/null)" ]]; then
  echo "no current $nightly here: unpacking the newest nightly"
  fetched="$(python3 scripts/cmux-next/fetch-nightly-dmg.py "$work/nightly")"
  echo "$fetched"
  nightly="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["app"])' "$fetched")"
fi
export CMUX_APP_TRY_TIP=1 CMUX_TIP_POOL_DIR="$work/pool" CMUX_TIP_POOL_FROM="$nightly" CMUX_APP_TRY_REPO="$repo"

stop_copies() {
  for name in tip-1 tip-2; do scripts/cmux-next/side-instance.sh stop "$name" >/dev/null 2>&1 || true; done
}
trap stop_copies EXIT

tip() { "$cli" app try tip "$@"; }
tip --keep --size 2 --once
tip --keep --size 2 --once
for i in $(seq 1 "$leases"); do
  start="$(python3 -c 'import time; print(time.time())')"
  tip --as "measure-$i" >/dev/null
  python3 -c 'import sys,time; print(f"lease {sys.argv[1]} wall_ms={int((time.time()-float(sys.argv[2]))*1000)}")' "$i" "$start"
  tip --drop
  tip --keep --size 2 --once
done
echo "--- status"
tip --status --json
echo "--- launches"
cat "$CMUX_TIP_POOL_DIR/launches.jsonl" 2>/dev/null || true
