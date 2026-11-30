#!/usr/bin/env bash
# Temporary (dropped before land): repeats the four Chief tests that hung in ios macos run 46344262185
# under the hang watchdog, so a hang leaves stack samples.
set -u
out="${FAST_CHECKS_OUT:-/tmp/chief-hang-out}"
mkdir -p "$out"
(cd cmux-next-ios/rust && rustup toolchain install "$(sed -n 's/^channel = "\(.*\)"$/\1/p' rust-toolchain.toml)" --profile minimal)
bash scripts/ci/ios_link_ffi.sh 8 || exit 1
hung=0
skips="--skip CmuxMobileInstantPerfTests --skip TerminalSelfRecoveryTests --skip MockTerminalStreamMemoryTests --skip CmuxMobileAuthTests --skip CmuxMobileDesignCoreTests --skip CmuxMobileModelTests --skip CmuxMobileNotificationsTests --skip CmuxMobileRealtimeTests --skip CmuxMobileTransportTests"
# The four alone passed 5 of 5 in 1 s (run 46479920346): the hang needs the full parallel kit run, as in the red.
for i in 1 2 3; do
  # shellcheck disable=SC2086
  python3 scripts/ci/hung_test_watchdog.py --stall-seconds 240 --sample-seconds 5 --label "kit-$i" -- \
    swift test --package-path cmux-next-ios/CmuxMobileKit $skips > "$out/kit-$i.log" 2>&1 || hung=1
  grep -n "made no progress\|timed out\|did not finish\|Stack sample\|^ *[0-9]* .*Thread_\|DispatchQueue_1\|com.apple.main-thread" "$out/kit-$i.log" | head -80
  tail -15 "$out/kit-$i.log"
done
for i in $(seq 1 20); do
  python3 scripts/ci/hung_test_watchdog.py --stall-seconds 120 --sample-seconds 5 --label "fwd-$i" -- \
    swift test --package-path cmux-next-ios/CmuxMobileKit --filter LocalhostForwarderTests > "$out/fwd-$i.log" 2>&1 || { hung=1; tail -40 "$out/fwd-$i.log"; }
done
echo "forwarder runs done, hung=$hung"
exit $hung
