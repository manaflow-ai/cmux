#!/usr/bin/env bash
# Probe only: the runner's `one` and `heavy` on a Mac, with a planted suite that never ends.
set -uo pipefail
export DEVELOPER_DIR="$CMUX_CI_XCODE_APP/Contents/Developer"
bash scripts/ci/package-test-lane.sh suite Packages/macOS/CmuxNext CmuxNextLayoutTests.PlantedBGoodTests || exit 1
cd Packages/macOS/CmuxNext || exit 1
S=../../../scripts/cmux-next/swift-test-shards.py W=../../../scripts/cmux-next/swift-test-with-hang-sampler.sh
for mode in --no-parallel ""; do
  CMUX_NEXT_TEST_STUCK_SECONDS=60 python3 "$S" one --name "planted suites" --wrapper "$W" --deadline $(( $(date +%s) + 1500 )) \
    -- $mode --filter 'CmuxNextLayoutTests\.Planted'
  echo "PROBE one ${mode:-side-by-side} rc $?"
done
for w in "" 1; do
  t=$(date +%s)
  CMUX_NEXT_SWIFT_TEST_WIDTH="$w" python3 "$S" heavy --tests-root Tests --targets all --wrapper "$W" \
    --product-tool ../../../scripts/ci/swift_test_product.py
  echo "PROBE heavy width=${w:-default} rc $? seconds $(( $(date +%s) - t ))"
done
