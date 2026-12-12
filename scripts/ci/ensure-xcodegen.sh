#!/usr/bin/env bash
# Put the pinned, checksum-verified XcodeGen on PATH for a workflow job, without Homebrew, and print its path.
#
#   bash scripts/ci/ensure-xcodegen.sh
#
# Fleet Mac jobs run as their own users (RFD 0106) and cannot write the shared /opt/homebrew, so a
# `brew install xcodegen` step fails there (run 48220008091: "/opt/homebrew/Cellar is not writable").
# fetch-xcodegen.sh does the fetch (the fleet's tool install, the per-user cache, then an authenticated
# download; pass GH_TOKEN so a fleet Mac is not refused anonymously) and verifies the sha256. In a job,
# the binary's directory is appended to $GITHUB_PATH: call this after any other PATH line the step
# writes, since the last line written wins. tests/test_ci_no_brew_install_on_fleet_macs.py keeps
# workflow steps on this helper and holds the pin to cmux-next-ios-sim.sh's.
set -euo pipefail

XCODEGEN_VERSION="${XCODEGEN_VERSION:-2.46.0}"
XCODEGEN_SHA256="${XCODEGEN_SHA256:-4d9e34b62172d645eed6457cac13fc222569974098ef4ee9c3368bedf0196806}"

dest="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cmux-xcodegen-$XCODEGEN_VERSION"
bin="$(bash "$(dirname "${BASH_SOURCE[0]}")/fetch-xcodegen.sh" "$XCODEGEN_VERSION" "$XCODEGEN_SHA256" "$dest")" || exit 3
[[ -x "$bin" ]] || { echo "error: no xcodegen at $bin" >&2; exit 3; }
if [[ -n "${GITHUB_PATH:-}" ]]; then
  dirname "$bin" >> "$GITHUB_PATH"
fi
echo "$bin"
