#!/usr/bin/env bash
# Run both window modes in one display session. Pass build=NUMBER from the signed arm64 feed.
set -euo pipefail
cd "$(dirname "$0")/../.."
exec python3 scripts/measure/mac-screen-replay-pair.py "$@"
