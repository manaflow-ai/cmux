#!/usr/bin/env bash
# The device hub's WebSocket upgrade from this Mac, plain and shaped like the cmux app's socket (gate protocol class,
# build space, bearer), unauthenticated: one line per variant with the seconds to the hub's answer, or "NOT answered
# in 15 s". See hub-ws-upgrade-probe.swift. Reads no secret.
#   cmux-ci run --class light --script scripts/measure/hub-ws-upgrade-probe.sh --ref SHA [--arg=HOST]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
host="${1:-cmux-device-hub-dev.debussy.workers.dev}"
echo "host $(hostname -s), macOS $(sw_vers -productVersion), hub $host"
xcrun swift "$here/hub-ws-upgrade-probe.swift" "$host"
