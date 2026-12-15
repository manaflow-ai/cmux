#!/usr/bin/env bash
# App pane latency per presenter (scripts/cmux-next/app-pane-latency.py): a 120 fps movie through the pane's viewer
# (decoded to the glass) and, where this Mac grants Screen Recording and Accessibility, key press to a changed pixel
# with Doom as the app, on a 120 Hz virtual display. Needs a logged-in console:
#   cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/app-pane-latency.sh \
#     --ref <sha> --artifact artifacts/split-spring/report.json [--arg=--parts=present] [--arg=--record]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
exec "$here/split-spring.sh" --app-cache --vdisplay=120 --vdisplay-hold=1800 --suite=app-pane-latency "$@"
