#!/usr/bin/env bash
# The ifAuto move (#73665): the three auto_journey tests it changes run and pass, and clippy is
# clean. A test that does not run fails this script. The Swift logic ratchet is the PR's own job
# (swift-acpmux-protocol.yml): a fast-checks runner cannot fetch the base branch to compare.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root/cmux-tui"
log=$(mktemp)
cargo test -p acpmux --test auto_journey -- \
  a_chat_the_laptop_is_asked_to_move_mid_turn_goes_on_once_there_and_once_back_home \
  a_move_with_no_cloud_machine_says_so_and_changes_nothing \
  cloud_asked_for_a_chat_with_auto_off_that_cannot_move_leaves_auto_off 2>&1 | tee "$log"
for test in a_chat_the_laptop_is_asked_to_move_mid_turn_goes_on_once_there_and_once_back_home \
  a_move_with_no_cloud_machine_says_so_and_changes_nothing \
  cloud_asked_for_a_chat_with_auto_off_that_cannot_move_leaves_auto_off; do
  grep -Eq "^test .*::$test \.\.\. ok$" "$log" || { echo "FAIL: $test did not run and pass" >&2; exit 1; }
done
cargo clippy -p acpmux --tests -- -D warnings
