#!/usr/bin/env bash
# The App Store shelf check: every Discover listing installs and shows something (no pane, web page, native
# page or placed widget tile after install fails it). Run from the repository root with the cmux-tui Rust
# toolchain and the ghostty-next submodule set up. Both callers run it: .github/workflows/app-store-shelf.yml
# (pull requests and pushes touching the shelf) and nightly.yml check-nightly-app-store-shelf (the exact build
# commit of every NEXT nightly, which publishes nothing unless it passes). Leo, 2026-11-16: "if i click install
# it means it works". The tests: cmux-tui/crates/cmux-tui/tests/cli/apps_store.rs.
set -euo pipefail
log="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/shelf.log"
# No debug info and no incremental cache: the test build of cmux-tui with full debug info filled the Linux
# runner (nightly-next runs 45607031207 and 45627136798, 2026-11-25: "No space left on device" writing
# target/debug/deps), so the shelf went red, the publication gate refused the build, and the nightly feed sat
# on one build for hours. Leo: "are nightlies not publishin? where the priority?" A test failure still prints
# its panic message and line; only a backtrace loses its source lines.
#
# Warm first: the last feat-cmux-next push's cmux_next_ daemon-tests build (scripts/ci/cmux-tui-test-target.sh, read
# only; a miss builds cold), in that build's env word for word, since its fingerprints hold it. Cold, this step compiled
# 660 crates for 12m53s of a 13.3 min job (job 140527060347, #61750's head, the goal ios-ci-under-5min's second slowest
# check). On a hit, the workspace crates keep the profile's line-tables debug info, as the saved build has: forcing 0
# would rebuild all of them. The saved target is at most 14 GiB, and the restore needs 30 GiB free, so the disk guard
# above still applies to a cold build.
export CARGO_NET_RETRY=10 CARGO_HTTP_TIMEOUT=120 CARGO_HTTP_MULTIPLEXING=false CMUX_GHOSTTY_SRC=""
export GHOSTTY_ZIG_SOURCE=ghostty-next CARGO_INCREMENTAL="${CARGO_INCREMENTAL:-0}"
unset CMUX_ZIG ZIG
cd cmux-tui
restore_log="$(mktemp)"
# The shelf's own cargo seed (scripts/ci/app-store-shelf-cargo-key.sh, restored by the caller) wins when it came back:
# it was built in this script's debug-0 env, so only the changed crates rebuild (168 crates, 17 min: seed job
# 140989955496). The daemon-tests target was built in another env, so taking it over the seed rebuilt third-party crates
# too, with line tables: 384 crates for 2194 s (job 140916108486), and 4 shelf jobs hit the 45 min limit mid-build
# (141098972262, 141147016791, 2026-11-28), slower than a cold debug-0 build (744 crates, 1600 s).
if [[ -d target/debug && -z "${APP_STORE_SHELF_DAEMON_TARGET:-}" ]]; then
  echo "app store shelf: the shelf cargo seed is restored; kept (debug 0), daemon-tests target not taken" | tee "$restore_log"
else
  ../scripts/ci/cmux-tui-test-target.sh restore 2>&1 | tee "$restore_log" || true
fi
if ! grep -q 'test target: hit' "$restore_log"; then
  export CARGO_PROFILE_DEV_DEBUG="${CARGO_PROFILE_DEV_DEBUG:-0}" CARGO_PROFILE_TEST_DEBUG="${CARGO_PROFILE_TEST_DEBUG:-0}"
fi
rm -f "$restore_log"
shelf_tests() {
  cargo test --locked -p cmux-tui --test it -- \
    every_shipped_store_listing_has_an_open_target_or_working_setting_switch \
    a_command_only_store_listing_has_nothing_to_open_after_install \
    a_first_party_store_app_built_into_the_store_folder_is_listed_not_installed \
    --test-threads=1 2>&1 | tee "$log"
}
build_start=$SECONDS
# A warm hit keeps line tables, so a changed acpmux rebuilds with them, and its lib's rustc alone outgrows a cmux-linux
# slot's memory.max 14 GiB: the kernel SIGKILLed it (App Store shelf runs 46146928148, 46149212418, 46169673311 on
# feat-cmux-next, 2026-11-28, `rustc --crate-name acpmux ... -C debuginfo=line-tables-only` "signal: 9, SIGKILL"),
# while the shelf cargo seed's debug-0 build of the same acpmux fits there (run 46184000208). One retry without debug
# info, as a miss builds, rather than a red that judged no listing.
status=0
shelf_tests || status=$?
if (( status != 0 )) && grep -q 'signal: 9, SIGKILL' "$log"; then
  if [[ "${CARGO_PROFILE_DEV_DEBUG:-}" != 0 ]]; then
    echo "::warning title=App Store shelf::a rustc was SIGKILLed (memory) on the warm line-tables build; retrying without debug info"
    export CARGO_PROFILE_DEV_DEBUG=0 CARGO_PROFILE_TEST_DEBUG=0
    status=0
    shelf_tests || status=$?
  fi
  if (( status != 0 )) && [[ "${CARGO_BUILD_JOBS:-}" != 1 ]] && grep -q 'signal: 9, SIGKILL' "$log"; then
    echo "::warning title=App Store shelf::a rustc was SIGKILLed (memory) under parallel cargo jobs; retrying with CARGO_BUILD_JOBS=1"
    export CARGO_BUILD_JOBS=1
    status=0
    shelf_tests || status=$?
  fi
fi
(( status == 0 )) || exit "$status"
echo "app store shelf: cargo build and test $((SECONDS - build_start)) s, $(grep -cE '^ +Compiling ' "$log" || true) crates compiled"
# A filter that matches nothing passes with 0 tests: that judged nothing.
grep -Eq 'test result: ok\. 3 passed' "$log" || {
  echo "::error title=App Store shelf::expected the 3 shelf tests to run and pass"; exit 1; }
