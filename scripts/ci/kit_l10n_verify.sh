#!/usr/bin/env bash
# Temporary (dropped before land): runs the 12 failing kit assertions at the feat-cmux-next tip,
# then at this head (tip + fix), then the full kit as the ios-kit-macos step runs it.
set -u
out="${FAST_CHECKS_OUT:-/tmp/kit-l10n-out}"
mkdir -p "$out"
(cd cmux-next-ios/rust && rustup toolchain install "$(sed -n 's/^channel = "\(.*\)"$/\1/p' rust-toolchain.toml)" --profile minimal)
bash scripts/ci/ios_link_ffi.sh 8 || exit 1
pkg=cmux-next-ios/CmuxMobileKit
files="$pkg/Sources/CmuxMobileAgentChat/ChatPolishModel.swift $pkg/Tests/CmuxMobileTerminalTests/TerminalFitToPhoneMemoryTests.swift"
filter="EventInspectorCoalesceTests|TerminalFitToPhoneMemoryTests"
fixed=$(git rev-parse HEAD)
base=$(git rev-list --max-count=1 --first-parent HEAD~2)
# shellcheck disable=SC2086
git checkout "$base" -- $files
swift test --package-path $pkg --filter "$filter" > "$out/tip.log" 2>&1; echo "tip ($base) exit=$?"
grep -E '✘ Test .* failed|Test run with' "$out/tip.log" | tail -8
# shellcheck disable=SC2086
git checkout "$fixed" -- $files
swift test --package-path $pkg --filter "$filter" > "$out/fixed.log" 2>&1; f=$?; echo "fixed exit=$f"
grep -E '✘|Test run with' "$out/fixed.log" | tail -8
skips="--skip CmuxMobileInstantPerfTests --skip TerminalSelfRecoveryTests --skip MockTerminalStreamMemoryTests --skip CmuxMobileAuthTests --skip CmuxMobileDesignCoreTests --skip CmuxMobileModelTests --skip CmuxMobileNotificationsTests --skip CmuxMobileRealtimeTests --skip CmuxMobileTransportTests"
# shellcheck disable=SC2086
python3 scripts/ci/hung_test_watchdog.py --stall-seconds 240 --sample-seconds 5 --label kit -- \
  swift test --package-path $pkg $skips > "$out/kit.log" 2>&1; k=$?; echo "full kit exit=$k"
grep -E '✘ Test .* failed|Test run with|made no progress' "$out/kit.log" | tail -15
exit $(( f || k ))
