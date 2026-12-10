#!/usr/bin/env bash
# Visual-diff probe for cmux#79109 (not for merge). Every step is bounded so a hang names where it stopped.
set -uo pipefail
out="${FAST_CHECKS_OUT:-$PWD/probe-out}"; mkdir -p "$out"; work="$(mktemp -d)"
bound() { local s=$1; shift; echo "+ [$(date -u +%T) bound ${s}s] $*" >&2; perl -e 'my $s=shift; my $p=fork; if(!$p){setpgrp(0,0); exec @ARGV; exit 127} $SIG{ALRM}=sub{kill 9,-$p; kill 9,$p; exit 124}; alarm $s; waitpid($p,0); exit($?>>8)' "$s" "$@"; local rc=$?; echo "  -> exit $rc" >&2; return $rc; }
id; echo "DEVELOPER_DIR=${DEVELOPER_DIR:-}"; bound 20 xcode-select -p; ls -d /Applications/Xcode*.app 2>&1
bound 90 xcrun --find xcodebuild
bound 120 xcodebuild -version || { echo "xcodebuild -version did not answer"; exit 3; }
bound 240 xcrun simctl list devices available -j > "$work/devs.json" || { echo "simctl did not answer"; exit 4; }
udid="$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))["devices"]
rows = [(rt, dev) for rt, devs in d.items() if "iOS" in rt for dev in devs if dev["name"].startswith("iPhone")]
rows.sort(key=lambda r: r[0]); print(rows[-1][1]["udid"])' "$work/devs.json")"
echo "simulator: $udid"
cd Packages/iOS/CmuxConversation
bound 1500 xcodebuild test -scheme CmuxConversation-Package -destination "id=$udid" \
  -only-testing:CmuxConversationUIProbeTests -derivedDataPath "$work/dd" -resultBundlePath "$work/probe.xcresult" \
  CODE_SIGNING_ALLOWED=NO > "$out/xcodebuild.log" 2>&1; status=$?
tail -40 "$out/xcodebuild.log"
mkdir -p "$out/attachments"
bound 120 xcrun xcresulttool export attachments --path "$work/probe.xcresult" --output-path "$out/attachments"
ls -la "$out/attachments"
exit $status
