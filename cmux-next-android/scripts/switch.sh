#!/usr/bin/env bash
# Match the iOS switch.sh entry point. Use --device usb-<masked-id> repeatedly
# or --all-usb for connected USB phones. Never passes raw ids to the command.
set -euo pipefail
exec python3 -IB "$(dirname "${BASH_SOURCE[0]}")/switch.py" "$@"
