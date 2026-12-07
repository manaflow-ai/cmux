#!/bin/bash
# Re-review scripts/cmux-next/chromium-objc-contract.json against the pinned CEF engine on a fleet Mac, for a
# Linux lane that has no Mac: after a CEF bump, the crash-class job fails until `reviewed_for` matches the
# engine. This runs the checker's --write against the engine `cmux-ci run --cef` seeds, then prints the
# rewritten contract between markers. New selectors come in as `unreviewed`; the lane reviews them and commits.
#   cmux-ci run --class light --label measure --script scripts/measure/cef-objc-contract.sh --ref <sha> \
#     --cef sha256:<sha256 in scripts/cmux-next/cef-manifest.json>
set -euo pipefail
cd "$(dirname "$0")/../.."
cef="${CMUX_CI_CEF_DIR:?CMUX_CI_CEF_DIR must name the unpacked engine (cmux-ci run --cef)}"
fw="$(find "$cef" -maxdepth 4 -type d -name 'Chromium Embedded Framework.framework' | head -1)"
[[ -n "$fw" ]] || { echo "cef-objc-contract: no Chromium Embedded Framework.framework under $cef" >&2; exit 1; }
echo "CEF-OBJC-CONTRACT host=$(hostname) macos=$(sw_vers -productVersion) framework=$fw"
status=0
python3 -I scripts/cmux-next/check-cef-objc-contract.py --framework "$fw" --write || status=$?
echo "----- BEGIN chromium-objc-contract.json -----"
cat scripts/cmux-next/chromium-objc-contract.json
echo "----- END chromium-objc-contract.json -----"
exit "$status"
