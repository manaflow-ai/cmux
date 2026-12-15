#!/usr/bin/env bash
# Kitty graphics frames in a cmux NEXT terminal (scripts/cmux-next/kitty-frame-memory.py): memory per process over N
# frames of one replaced image id, of new ids with deletes, and of new ids with no deletes, plus frames/s, on a 120 Hz
# virtual display. Flat memory is the goal (cmux#83876's Doom step was killed at 15.0 GB). Needs a logged-in console:
#   cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/kitty-frame-memory.sh \
#     --ref <sha> --artifact artifacts/split-spring/report.json [--arg=--frames=3000] [--arg=--modes=same]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
exec "$here/split-spring.sh" --app-cache --vdisplay=120 --vdisplay-hold=1500 --suite=kitty-frame-memory "$@"
