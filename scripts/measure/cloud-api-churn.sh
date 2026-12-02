#!/usr/bin/env bash
# Child processes and new file-system paths per minute of the app's Cloud API calls, a child per call against one
# daemon connection (scripts/measure/cloud-api-churn.py). Fetches this tree's cmux-tui. macOS only.
#   scripts/measure/cloud-api-churn.sh [--seconds 60] [--rate 12]
set -euo pipefail
cd "$(dirname "$0")/../.."
bin="$(bash scripts/cmux-next/pin-cmux-tui.sh path 2>/dev/null || true)"
if [ ! -x "$bin" ]; then
  bash scripts/cmux-next/pin-cmux-tui.sh fetch >&2 || true
  bin="$(bash scripts/cmux-next/pin-cmux-tui.sh path 2>/dev/null || true)"
fi
if [ ! -x "$bin" ]; then
  bin="$(bash scripts/cmux-next/pin-cmux-tui.sh path pin 2>/dev/null || true)"
fi
[ -x "$bin" ] || { echo "cloud-api-churn: no cmux-tui for this tree" >&2; exit 3; }
sw_vers 2>/dev/null || true
exec python3 -I scripts/measure/cloud-api-churn.py --cli "$bin" "$@"
