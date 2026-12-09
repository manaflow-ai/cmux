#!/usr/bin/env bash
set -o pipefail
bash scripts/ci/ensure-swift.sh >/dev/null 2>&1 || echo "ensure-swift failed"
out="${FAST_CHECKS_OUT:-/tmp}/build.log"
CMUX_SWIFTPM_TARGET_LINUX=1 swift build --package-path cmux-next-ios/CmuxMobileKit --build-tests 2>&1 | tee "$out" | tail -5
rc=$?
grep -E "error:" "$out" | sort -u | head -200
exit $rc
