#!/usr/bin/env bash
# Which clock each "seconds since boot" a cmux-next Mac reads is on: ProcessInfo.systemUptime, mach absolute and
# continuous time, CLOCK_UPTIME_RAW / CLOCK_MONOTONIC_RAW, CACurrentMediaTime, and NSEvent.timestamp of a fresh
# CGEvent (the clock `debug.key` and AppKit stamp keys with), plus how long the Mac has slept since boot. Measures
# why the tab_close burst bench saw every input age ~49 h off (the host's sleep) on a Mac that had slept.
#   cmux-ci run --class light --measurement --label measure --script scripts/measure/event-clock-probe.sh --ref <sha> --timeout 600
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
work=$(mktemp -d "${TMPDIR:-/tmp}/event-clock-probe.XXXXXX")
trap 'rm -rf "$work"' EXIT
hostname; sw_vers -productVersion; sysctl -n kern.boottime
xcrun swiftc -O -o "$work/probe" scripts/measure/event-clock/event-clock-probe.swift || exit 3
"$work/probe"
