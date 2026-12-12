#!/usr/bin/env bash
# Fleet entry for the one-file UI edit rebuild timing (ui-modules lane; RFD ui-module-split): per UI area of cmux
# NEXT, what a comment, a new private func and a new public func in one view file cost an incremental Debug build of
# the app's Swift, with -showBuildTimingSummary and the Swift files compiled per target. Run it before and after
# each module split slice, on a quiet host, at each commit:
#   cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/ui-edit-rebuild.sh \
#     --ref <sha> --artifact artifacts/ui-edit-rebuild/report.json --timeout 10800 [--arg=--areas=sidebar,chat]
# After a move, give the area's new path: --arg=--file=sidebar=Packages/.../NewModule/File.swift.
# The log prints UI-EDIT-REBUILD-ROW {json} per build and UI-EDIT-REBUILD {json} at the end.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
# A step's checkout has empty submodules; the package's CmuxGhosttyKit binary target needs the prebuilt xcframework.
if [ ! -f GhosttyKit.xcframework/Info.plist ]; then
  rm -rf GhosttyKit.xcframework
  if [ -z "${GHOSTTY_SHA:-}" ] && [ ! -e ghostty/.git ]; then
    GHOSTTY_SHA="$(git rev-parse HEAD:ghostty)"
    export GHOSTTY_SHA
  fi
  if [ -z "${GHOSTTYKIT_ARCHIVE_CACHE_DIR:-}" ] && [ -n "${CI_SHARED_CACHE_DIR:-}" ]; then
    export GHOSTTYKIT_ARCHIVE_CACHE_DIR="$CI_SHARED_CACHE_DIR/ghosttykit-archives"
  fi
  ./scripts/download-prebuilt-ghosttykit.sh
fi
if [[ -z "${DEVELOPER_DIR:-}" && -f scripts/select-ci-xcode.sh ]]; then
  envf="$(mktemp)"
  CMUX_CI_SKIP_XCODE_SELECT=1 GITHUB_ENV="$envf" /bin/bash scripts/select-ci-xcode.sh >/dev/null
  DEVELOPER_DIR="$(sed -n 's/^DEVELOPER_DIR=//p' "$envf" | tail -1)"
  rm -f "$envf"
  export DEVELOPER_DIR
fi
unset SDKROOT
echo "UI-EDIT-REBUILD-MACHINE sha=$(git rev-parse HEAD) model=$(sysctl -n hw.model) cores=$(sysctl -n hw.ncpu) macos=$(sw_vers -productVersion) xcode=\"$(xcodebuild -version | tr '\n' ' ')\" load=\"$(uptime | sed 's/.*load averages*: //')\""
python3 scripts/measure/ui-edit-rebuild.py --out "$(pwd)/artifacts/ui-edit-rebuild" "$@"
