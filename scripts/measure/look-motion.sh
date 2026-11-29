#!/usr/bin/env bash
# Fleet entry for look_motion_record.py (the codex look's Send/Stop morph and the claude-code look's live line tokens,
# recorded off the display through CuaDriver). Arguments pass through (dmg=https://... for one DMG).
#   cmux-ci run --class exclusive --measurement --label measure --display --script scripts/measure/look-motion.sh \
#     --ref <feat-cmux-next sha> --artifact .build/look-motion/report.tgz --timeout 3600
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
exec python3 -I scripts/measure/look_motion_record.py "$@"
