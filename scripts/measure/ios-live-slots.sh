#!/usr/bin/env bash
# How many warm phones (and Mac tip copies) this fleet Mac holds, by memory pressure: scripts/ios-live/measure-slots.py
# run as a fleet step (cmux-ci run --class exclusive --measurement --artifact ios-live-slots.json) on any Mac, no
# preview-pool lease or ssh route needed. Its own simulator set under a temp root; the phones it made are deleted.
# Usage: ios-live-slots.sh [MAX_PHONES=12] [MAC_COPIES=2] [SAMPLE_S=30]
set -euo pipefail
cd "$(dirname "$0")/../.."
root="$(mktemp -d "${TMPDIR:-/tmp}/ios-live-slots.XXXXXX")"
trap 'xcrun simctl --set "$root/measure/sims" shutdown all >/dev/null 2>&1 || true; rm -rf "$root"' EXIT
python3 scripts/ios-live/measure-slots.py "$root" ios-live-slots.json "${1:-12}" "${2:-2}" "${3:-30}"
cat ios-live-slots.json
