#!/usr/bin/env bash
# Child processes and new file-system paths per minute of the app's Cloud API calls, a child per call against one
# daemon connection (scripts/measure/cloud-api-churn.py). Uses this tree's cmux-tui when it is published (one look,
# no wait), else the pinned one: both serve `cloud api` and the `cloud.*` operations. macOS only.
#   scripts/measure/cloud-api-churn.sh [--seconds 60] [--rate 12]
set -euo pipefail
cd "$(dirname "$0")/../.."
pin=scripts/cmux-next/pin-cmux-tui.sh
bin="$(bash "$pin" path 2>/dev/null || true)"
if [ ! -x "$bin" ]; then
  CMUX_TUI_TREE_WAIT_SECONDS=0 bash "$pin" fetch >&2 || true
  bin="$(bash "$pin" path 2>/dev/null || true)"
fi
if [ ! -x "$bin" ]; then
  echo "cloud-api-churn: this tree's cmux-tui is not published; using the pinned one" >&2
  bash "$pin" fetch --pin >&2 || true
  bin="$(bash "$pin" path --pin 2>/dev/null || true)"
fi
[ -x "$bin" ] || { echo "cloud-api-churn: no cmux-tui (tree or pin)" >&2; exit 3; }
sw_vers 2>/dev/null || true
"$bin" --version 2>/dev/null || true
exec python3 -I scripts/measure/cloud-api-churn.py --cli "$bin" "$@"
