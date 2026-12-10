#!/usr/bin/env bash
# Visual-diff probe for cmux#79109 (not for merge): renders the video overlay and the composer progress card with
# the loading spinner on an iOS simulator and writes the PNG attachments to $FAST_CHECKS_OUT (or ./probe-out).
set -euo pipefail
out="${FAST_CHECKS_OUT:-$PWD/probe-out}"
mkdir -p "$out"
work="$(mktemp -d)"
sw_vers; xcodebuild -version
udid="$(xcrun simctl list devices available -j | python3 -c '
import json, sys
d = json.load(sys.stdin)["devices"]
rows = [(rt, dev) for rt, devs in d.items() if "iOS" in rt for dev in devs if dev["name"].startswith("iPhone")]
rows.sort(key=lambda r: r[0])
print(rows[-1][1]["udid"])')"
echo "simulator: $udid"
xcrun simctl list devices | grep "$udid" || true
cd Packages/iOS/CmuxConversation
status=0
xcodebuild test -scheme CmuxConversation-Package -destination "id=$udid" \
  -only-testing:CmuxConversationUIProbeTests -derivedDataPath "$work/dd" -resultBundlePath "$work/probe.xcresult" \
  CODE_SIGNING_ALLOWED=NO -quiet > "$out/xcodebuild.log" 2>&1 || status=$?
tail -40 "$out/xcodebuild.log"
mkdir -p "$out/attachments"
xcrun xcresulttool export attachments --path "$work/probe.xcresult" --output-path "$out/attachments" || true
ls -la "$out/attachments"
exit $status
