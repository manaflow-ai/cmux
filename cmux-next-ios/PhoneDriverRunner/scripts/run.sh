#!/bin/bash
# Start the driver runner on one phone and keep it serving until it is stopped (Ctrl-C, or the Mac sends `stop`).
#
#   run.sh XCTESTRUN UDID [PORT]
#
# `xcodebuild test-without-building` installs the signed runner and host app (build.sh) on the phone and starts
# DriverRunnerTests/testServe, which listens on the phone's 127.0.0.1:PORT (default 47391). The Mac reaches it
# over USB through usbmuxd (cmux's XCTestIPhoneDriver does this itself; this script is for a person or a probe).
set -euo pipefail
xctestrun="$1" udid="$2" port="${3:-47391}"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export TEST_RUNNER_CMUX_PHONE_DRIVER_PORT="$port"
export TEST_RUNNER_CMUX_PHONE_DRIVER_BIND="${CMUX_PHONE_DRIVER_BIND:-}" TEST_RUNNER_CMUX_PHONE_DRIVER_TOKEN="${CMUX_PHONE_DRIVER_TOKEN:-}"
exec xcodebuild test-without-building -xctestrun "$xctestrun" -destination "id=$udid" \
  -only-testing:CmuxPhoneDriverRunner/DriverRunnerTests/testServe \
  -test-timeouts-enabled NO -collect-test-diagnostics never -resultBundlePath "${TMPDIR:-/tmp}/cmux-phone-driver-$udid-$$.xcresult"
