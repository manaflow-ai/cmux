#!/usr/bin/env bash
# Doom timedemo frames/s per surface (scripts/cmux-next/doom-timedemo-bench.py): one Freedoom demo played as fast as
# each surface draws it, headless, in a cmux NEXT terminal (kitty graphics) and in a cmux NEXT Chromium tab (WASM),
# on a 120 Hz virtual display. Deterministic, so the number compares across PRs. Needs a logged-in console:
#   cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/doom-timedemo.sh \
#     --ref <sha> --artifact artifacts/split-spring/report.json [--arg=--runs=3] [--arg=--doctor=10]
# --arg=--doctor=S also runs the RFD 0109 profiler (`cmux app perf doctor`) over each app surface's run.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
exec "$here/split-spring.sh" --app-cache --vdisplay=120 --vdisplay-hold=1500 --suite=doom-timedemo "$@"
