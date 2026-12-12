# shellcheck shell=bash
# Sourced by scripts/ci/package-test-lane.sh and scripts/ci/run-swift-testing-suites.sh.
# Sets swift_test_debug_info_args: the SwiftPM debug-info option that every
# `swift build`/`swift test` of one CI or fleet test run passes, the build and
# the test runs alike (a run whose flags differ from the build's rebuilds).
#
# CMUX_SWIFT_TEST_DEBUG_INFO:
#   dwarf  SwiftPM's default (-g). swift-driver adds a dsymutil job to every
#          Darwin link with -g, so each test build also writes a dSYM of the
#          whole test bundle.
#   none   -debug-info-format none: no DWARF, no dSYM. The bundle keeps its
#          symbol table, so `sample` stacks (hung_test_watchdog.py) and crash
#          reports still name functions; lldb has no source lines.
# Default: none; dwarf for a sanitizer run (CMUX_SWIFT_SANITIZE), whose
# reports need source lines. Set dwarf to debug a test in lldb.
# Returns 2 on any other value.
#
# CMUX_SWIFT_TEST_INDEX_STORE:
#   off    --disable-index-store: skip SwiftPM index-while-building in headless
#          CI and fleet test runs (the default on macOS). Avoids emitting
#          thousands of IDE index unit/record files into
#          .build/<triple>/debug/index/store.
#   on     --enable-index-store: force index store emission.
#   auto   leave SwiftPM's default (--auto-index-store). The default on
#          Linux: SwiftPM finds XCTest tests there through the index store, so
#          --disable-index-store fails every test build of a package with
#          XCTest tests ("index store path does not exist", cmux run
#          48973522881).
# Returns 2 on any other value.
#
# CMUX_CI_CPU_BUDGET (set by the hq build fleet on a ci-step: the cores the
# worker granted it) adds --jobs with that count, so the step's builds use its
# grant and not every core of a host it shares (2026-10-10: two suite steps
# building at once ran a 14-core host at load 91). Build parallelism does not
# change the build's outputs, so the warm .build stays valid.
swift_test_debug_info_args=()
swift_test_debug_info_default=none
[ -z "${CMUX_SWIFT_SANITIZE:-}" ] || swift_test_debug_info_default=dwarf
case "${CMUX_SWIFT_TEST_DEBUG_INFO:-$swift_test_debug_info_default}" in
  dwarf) ;;
  none) swift_test_debug_info_args=(-debug-info-format none) ;;
  *)
    echo "CMUX_SWIFT_TEST_DEBUG_INFO must be dwarf or none (got '${CMUX_SWIFT_TEST_DEBUG_INFO}')" >&2
    return 2
    ;;
esac
swift_test_index_store_default=off
[ "$(uname -s)" = Darwin ] || swift_test_index_store_default=auto
case "${CMUX_SWIFT_TEST_INDEX_STORE:-$swift_test_index_store_default}" in
  off) swift_test_debug_info_args+=(--disable-index-store) ;;
  on) swift_test_debug_info_args+=(--enable-index-store) ;;
  auto) ;;
  *)
    echo "CMUX_SWIFT_TEST_INDEX_STORE must be off, on, or auto (got '${CMUX_SWIFT_TEST_INDEX_STORE}')" >&2
    return 2
    ;;
esac
if [[ "${CMUX_CI_CPU_BUDGET:-}" =~ ^[1-9][0-9]*$ ]]; then
  swift_test_debug_info_args+=(--jobs "$CMUX_CI_CPU_BUDGET")
fi
