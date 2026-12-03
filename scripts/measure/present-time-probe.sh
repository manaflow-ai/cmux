#!/usr/bin/env bash
# What a Metal drawable's presentedTime is on this Mac per layer setting (display sync on/off, with a transaction,
# present-after-minimum): scripts/measure/present-time-probe.swift. Goal screen-share-viewer-present. A CI step:
#   cmux-ci run --class exclusive --label measure --display --script scripts/measure/present-time-probe.sh --ref <sha> --timeout 300
# Prints `PTP ...` lines (`PTP lat` rows: commit to presentedTime per mode, fixed-60 Hz timer vs random phase vs drawable count). Exit 0 when any mode got a present time, 1 when none did, 3 the rig could not build it.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
work="$(mktemp -d "${TMPDIR:-/tmp}/present-time-probe.XXXXXX")"
trap 'rm -rf "$work"' EXIT
echo "PTP host $(scutil --get ComputerName 2>/dev/null || hostname -s) macOS $(sw_vers -productVersion) session $(launchctl managername)"
xcrun swiftc -O -o "$work/probe" scripts/measure/present-time-probe.swift 2>"$work/swiftc.log" \
  || { cat "$work/swiftc.log" >&2; exit 3; }
caffeinate -u -t 5 >/dev/null 2>&1 || true
"$work/probe" | tee "$work/out.txt"
grep -qE 'PTP mode=[a-z_A-Z0-9]+ frames=[0-9]+ presented=[1-9]' "$work/out.txt"
