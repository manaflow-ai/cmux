#!/usr/bin/env bash
# Temporary (dropped before land): repeats the four Chief tests that hung in ios macos run 46344262185
# under the hang watchdog, so a hang leaves stack samples.
set -u
out="${FAST_CHECKS_OUT:-/tmp/chief-hang-out}"
mkdir -p "$out"
(cd cmux-next-ios/rust && rustup toolchain install "$(sed -n 's/^channel = "\(.*\)"$/\1/p' rust-toolchain.toml)" --profile minimal)
bash scripts/ci/ios_link_ffi.sh 8 || exit 1
hung=0
for i in 1 2 3 4 5; do
  python3 scripts/ci/hung_test_watchdog.py --stall-seconds 120 --sample-seconds 5 --label "chief4-$i" -- \
    swift test --package-path cmux-next-ios/CmuxMobileKit \
      --filter 'aPartThatKeepsStallingFailsTheSendWithItsName|tryAgainSendsTheMessageTheFailedTurnAnswered|aReplyThatArrivesBeforeTheBatchedLiveCallbackMatchesItsRun|aDelayedLiveReplyStaysHiddenAfterTheNextUserMessage' \
    > "$out/chief4-$i.log" 2>&1 || hung=1
  tail -60 "$out/chief4-$i.log"
done
exit $hung
