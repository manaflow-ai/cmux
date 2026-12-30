#!/usr/bin/env bash

set -euo pipefail

if [ "$#" -ne 1 ] && { [ "$#" -ne 3 ] || [ "$2" != --repeat ]; }; then
  echo "usage: $0 <package-path> [--repeat N]" >&2
  exit 2
fi

package_path="$1"
# Opt-in admission: build/list once, then run each suite in fresh processes
# against those products. No retry may turn a failed repetition into a pass.
# Omit --repeat for the ordinary suite runner's existing retry policy.
admission=0
repetitions=1
if [ "$#" -eq 3 ]; then
  repetitions="$3"
  admission=1
  if ! [[ "$repetitions" =~ ^[1-9][0-9]{0,3}$ ]]; then
    echo "--repeat must be an integer from 1 to 9999" >&2
    exit 2
  fi
fi
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# A fleet step builds with its pool's pinned Xcode (scripts/ci/xcode-pins.txt), as
# package-test-lane.sh does, never the host's xcode-select default. On 2026-11-21
# two cloud Macs defaulted to Xcode 26.3 (Swift 6.2.4), whose generated
# Bundle.module takes CmuxNext's MainActor default isolation, so every nonisolated
# strings type failed to compile there (FileGridStrings first). The host default
# stays as it is (CMUX_CI_SKIP_XCODE_SELECT); a caller's DEVELOPER_DIR wins.
if [ -n "${CMUX_CI_STEP_KEY:-}" ] && [ -z "${DEVELOPER_DIR:-}" ]; then
  xcode_env="$(mktemp)"
  GITHUB_ENV="$xcode_env" CMUX_CI_SKIP_XCODE_SELECT=1 \
    "${CMUX_SELECT_CI_XCODE:-$script_dir/../select-ci-xcode.sh}" >&2 || { status=$?; rm -f "$xcode_env"; exit "$status"; }
  DEVELOPER_DIR="$(sed -n 's/^DEVELOPER_DIR=//p' "$xcode_env" | tail -n 1)"
  rm -f "$xcode_env"
  if [ -z "$DEVELOPER_DIR" ]; then
    echo "error: select-ci-xcode.sh selected no Xcode for this fleet step" >&2
    exit 1
  fi
  export DEVELOPER_DIR
fi
if [[ "${CMUX_CI_REQUIRED_MACOS_SDK_MAJOR:-}" == "export-settings" ]]; then
  if [ "$admission" -eq 1 ]; then
    echo "--repeat is for suites, not settings export" >&2
    exit 2
  fi
  source "$script_dir/swift-test-debug-info.sh"
  source "$script_dir/swiftpm-binary-module-guard.sh"
  swiftpm_binary_module_guard "$package_path" || exit $? # 75: fetch failed, no test ran
  # SwiftPM copies raw catalogs but can retain old compiled tables on warm
  # slots. Refresh them after building and before either exporter reads them.
  # On Xcode 27+ SwiftBuild (*/out/Products/*), build only the test target(s)
  # holding the two export suites instead of compiling all test targets.
  export_targeted=0
  export_targets=()
  export_bundle_args=()
  export_xctest_tool=""
  export_xctest_helper=""
  export_testing_helper=""
  export_platform_path=""
  export_sdk_path=""
  bin_path=""
  if [ "$(uname -s)" != Linux ] && [ "${CMUX_SWIFT_SUITE_TARGETED_BUILD:-1}" != 0 ] \
    && [ -f "$package_path/Package.swift" ] && [ -f "$script_dir/swift_static_suites.py" ]; then
    while IFS= read -r target_name; do
      [ -n "$target_name" ] && export_targets+=("$target_name")
    done < <(python3 "$script_dir/swift_static_suites.py" targets --exact-suites "$package_path" \
      ManagedPreferencesManifestTests SettingsSchemaExportTests 2>/dev/null || true)
    if [ "${#export_targets[@]}" -gt 0 ]; then
      bin_path="$(swiftpm_cached_bin_path "$package_path" ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} 2>/dev/null || true)"
      if [[ "$bin_path" == */out/Products/* ]]; then
        swift_test_bin="$(xcrun --find swift-test 2>/dev/null || true)"
        export_xctest_tool="$(xcrun --find xctest 2>/dev/null || true)"
        export_platform_path="$(xcrun --sdk macosx --show-sdk-platform-path 2>/dev/null || true)"
        export_sdk_path="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
        if [ -n "$swift_test_bin" ]; then
          export_xctest_helper="$(dirname "$swift_test_bin")/../libexec/swift/pm/swiftpm-xctest-helper"
          export_testing_helper="$(dirname "$swift_test_bin")/../libexec/swift/pm/swiftpm-testing-helper"
        fi
        if [ -x "$export_xctest_tool" ] && [ -x "$export_xctest_helper" ] && [ -x "$export_testing_helper" ] \
          && [ -d "$export_platform_path" ]; then
          export_targeted=1
        fi
      fi
    fi
  fi
  if [ "$export_targeted" -eq 1 ]; then
    export_fw_snapshot=""
    export_idx=0
    export_total="${#export_targets[@]}"
    for target_name in "${export_targets[@]}"; do
      export_idx=$((export_idx + 1))
      echo "Building target $target_name ($package_path) for settings export" >&2
      swift build --target "$target_name" ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} --package-path "$package_path" >&2 || {
        export_rc=$?
        [ -z "$export_fw_snapshot" ] || rm -rf "$export_fw_snapshot"
        exit "$export_rc"
      }
      if [ "$export_total" -gt 1 ] && [ "$export_idx" -lt "$export_total" ]; then
        [ -n "$export_fw_snapshot" ] || export_fw_snapshot="$(swiftpm_mk_fw_snapshot_dir "$bin_path")"
        swiftpm_snapshot_frameworks "$bin_path" "$export_fw_snapshot"
      fi
    done
    if [ -n "$export_fw_snapshot" ]; then
      swiftpm_restore_frameworks "$bin_path" "$export_fw_snapshot"
      rm -rf "$export_fw_snapshot"
    fi
    for target_name in "${export_targets[@]}"; do
      if [ -d "$bin_path/$target_name.xctest" ]; then
        export_bundle_args+=(--bundle "$bin_path/$target_name.xctest")
      else
        export_targeted=0
        export_bundle_args=()
        break
      fi
    done
  fi
  compile_catalogs="${CMUX_COMPILE_STRING_CATALOGS:-$script_dir/../cmux-next/compile-string-catalogs.sh}"
  if [ "$export_targeted" -eq 1 ]; then
    export_tmp="$(mktemp -d)"
    trap 'rm -rf "$export_tmp"' EXIT
    (cd "$package_path" && CMUX_SWIFT_BIN_PATH="$bin_path" "$compile_catalogs") >&2
    python3 "$script_dir/run_swift_test_bundle.py" --list "${export_bundle_args[@]}" \
      --xctest-helper "$export_xctest_helper" --helper "$export_testing_helper" \
      --platform "$export_platform_path" --sdk "$export_sdk_path" \
      --out "$export_tmp/discovered-tests.txt" --xctest-out "$export_tmp/xctest-tests.txt" >&2
    export_package_dir="$(cd "$package_path" && pwd -P)"
    CMUX_UPDATE_MDM_SCHEMA=1 CMUX_MAIN_THREAD_CHECKER="${CMUX_MAIN_THREAD_CHECKER:-off}" \
      python3 "$script_dir/run_swift_test_bundle.py" "${export_bundle_args[@]}" \
        --xctest "$export_xctest_tool" --helper "$export_testing_helper" \
        --platform "$export_platform_path" --sdk "$export_sdk_path" --cwd "$export_package_dir" \
        --tests "$export_tmp/discovered-tests.txt" --xctest-tests "$export_tmp/xctest-tests.txt" \
        --filter ManagedPreferencesManifestTests >&2
    CMUX_UPDATE_ACTION_SURFACES=1 CMUX_MAIN_THREAD_CHECKER="${CMUX_MAIN_THREAD_CHECKER:-off}" \
      python3 "$script_dir/run_swift_test_bundle.py" "${export_bundle_args[@]}" \
        --xctest "$export_xctest_tool" --helper "$export_testing_helper" \
        --platform "$export_platform_path" --sdk "$export_sdk_path" --cwd "$export_package_dir" \
        --tests "$export_tmp/discovered-tests.txt" --xctest-tests "$export_tmp/xctest-tests.txt" \
        --filter SettingsSchemaExportTests >&2
  else
    swift build ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} --package-path "$package_path" --build-tests
    bin_path="$(swift build ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} --package-path "$package_path" --show-bin-path)"
    (cd "$package_path" && CMUX_SWIFT_BIN_PATH="$bin_path" "$compile_catalogs")
    CMUX_UPDATE_MDM_SCHEMA=1 swift test ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} --package-path "$package_path" --skip-build --filter ManagedPreferencesManifestTests
    CMUX_UPDATE_ACTION_SURFACES=1 swift test ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} --package-path "$package_path" --skip-build --filter SettingsSchemaExportTests
  fi
  # Every file the two exporters write, from scripts/cmux-next/settings-exports.txt: the one list,
  # so an export added there reaches this artifact without a second edit here (review of #23915).
  settings_exports=()
  while IFS= read -r file; do settings_exports+=("$file"); done < <(
    sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "$script_dir/../cmux-next/settings-exports.txt")
  (( ${#settings_exports[@]} )) || {
    echo "scripts/cmux-next/settings-exports.txt lists no export" >&2
    exit 1
  }
  for file in "${settings_exports[@]}"; do
    echo "BEGIN_ARTIFACT:$file"
    base64 < "$file" | tr -d "\n"
    echo
    echo "END_ARTIFACT:$file"
  done
  exit 0
fi
suite_timeout_seconds="${CMUX_SWIFT_TEST_SUITE_TIMEOUT_SECONDS:-300}"
if ! [[ "$suite_timeout_seconds" =~ ^[1-9][0-9]*$ ]]; then
  echo "CMUX_SWIFT_TEST_SUITE_TIMEOUT_SECONDS must be a positive integer" >&2
  exit 2
fi
# Same stall rule as the package loop in ci-macos.yml: after the build, no test
# starting or finishing for this long is a hang.
stall_seconds="${CMUX_SWIFT_TEST_STALL_SECONDS:-180}"
if ! [[ "$stall_seconds" =~ ^[1-9][0-9]*$ ]]; then
  echo "CMUX_SWIFT_TEST_STALL_SECONDS must be a positive integer" >&2
  exit 2
fi
# Suites run in parallel, still one process per suite (process-global state
# stays inside one suite). 1 restores the serial run. The processes share one
# .build: SwiftPM's scratch-directory lock would make every `swift test` wait for
# the one before it (measured 2026-10-08: three 8 s suites took 27 s, 9 s with
# --ignore-lock), so parallel runs pass --ignore-lock. --skip-build writes no
# build output; the only shared write is the .build/debug symlink, which a
# losing process reports as a warning.
suite_jobs="${CMUX_SWIFT_TEST_SUITE_JOBS:-8}"
if ! [[ "$suite_jobs" =~ ^[1-9][0-9]*$ ]]; then
  echo "CMUX_SWIFT_TEST_SUITE_JOBS must be a positive integer" >&2
  exit 2
fi
# A fleet step runs with the cores its worker granted it (CMUX_CI_CPU_BUDGET,
# hq build-fleet internal/cpubudget). More suite processes than granted cores
# oversubscribe a host that runs other steps too (2026-10-10: load 88 on 14
# cores, and timing-sensitive suites failed), so the budget caps the jobs.
if [[ "${CMUX_CI_CPU_BUDGET:-}" =~ ^[1-9][0-9]*$ ]] && [ "$CMUX_CI_CPU_BUDGET" -lt "$suite_jobs" ]; then
  echo "CMUX_CI_CPU_BUDGET=$CMUX_CI_CPU_BUDGET caps the suite jobs at $CMUX_CI_CPU_BUDGET (was $suite_jobs)"
  suite_jobs="$CMUX_CI_CPU_BUDGET"
fi
lock_args=()
[ "$suite_jobs" -eq 1 ] || lock_args=(--ignore-lock)
# CMUX_SWIFT_TEST_DIRECT=1 runs each suite from the built test bundle the way
# `swift test` runs it (run_swift_test_bundle.py), without a SwiftPM process per
# suite: that process cost 1-2 s of startup per suite and opened .build/build.db,
# where 8 parallel suites hit "database is locked". Fleet 2026-10-09
# (CmuxNext at 2914cce3af0e, 1339 suites): the same suites passed both ways and
# the summed suite time halved. 0 keeps one `swift test --skip-build --filter`
# per suite (fallback until 2026-10-16).
direct="${CMUX_SWIFT_TEST_DIRECT:-1}"
if [ "$direct" != 0 ] && [ "$direct" != 1 ]; then
  echo "CMUX_SWIFT_TEST_DIRECT must be 0 or 1 (got '$direct')" >&2
  exit 2
fi
# CMUX_SWIFT_TEST_SHARD=i/n (1-based) splits one package's suites across n
# fleet steps: each shard builds, then runs every n-th suite of the sorted list,
# starting at the i-th. Round-robin over a sorted list is deterministic and keeps
# shard sizes within one suite of each other.
shard_index=1 shard_count=1
if [ -n "${CMUX_SWIFT_TEST_SHARD:-}" ]; then
  if ! [[ "$CMUX_SWIFT_TEST_SHARD" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]] \
    || [ "${BASH_REMATCH[1]}" -gt "${BASH_REMATCH[2]}" ]; then
    echo "CMUX_SWIFT_TEST_SHARD must be i/n with 1 <= i <= n (got '$CMUX_SWIFT_TEST_SHARD')" >&2
    exit 2
  fi
  shard_index="${BASH_REMATCH[1]}" shard_count="${BASH_REMATCH[2]}"
fi
# CMUX_SWIFT_TEST_SUITES=A,Target.B runs only the named suites (a bare suite name
# matches it in any test target), so a fleet step can run one suite of a package
# (cmux-ci run --env CMUX_SWIFT_TEST_SUITES=SidebarScrollCostTests). Every name
# must be a suite the package lists: a typo fails, never a green run of nothing.
caller_tui_tree_path="${CMUX_NEXT_TUI_TREE_PATH:-}"
only_suites=()
if [ -n "${CMUX_SWIFT_TEST_SUITES:-}" ]; then
  if ! [[ "$CMUX_SWIFT_TEST_SUITES" =~ ^[A-Za-z_][A-Za-z0-9_.]*(,[A-Za-z_][A-Za-z0-9_.]*)*$ ]]; then
    echo "CMUX_SWIFT_TEST_SUITES must be comma-separated suite names, Suite or Target.Suite (got '$CMUX_SWIFT_TEST_SUITES')" >&2
    exit 2
  fi
  IFS=, read -r -a only_suites < <(printf '%s\n' "$CMUX_SWIFT_TEST_SUITES")
  # Before the build (11-58 min on the fleet): refuse a name the package's test
  # sources never mention, a typo or another package's suite. The scan lets
  # through anything it is unsure of; the check after `swift test list` decides.
  # Only its exit 2 refuses; a scan that breaks lets the names through.
  precheck_status=0
  python3 "$script_dir/swift_suite_names_precheck.py" "$package_path" "${only_suites[@]}" || precheck_status=$?
  [ "$precheck_status" -ne 2 ] || exit 2
fi
# CMUX_SWIFT_TEST_DEBUG_INFO (dwarf|none): every swift call below passes the
# same debug-info option, so the suites reuse the list build.
# shellcheck source=scripts/ci/swift-test-debug-info.sh
source "$script_dir/swift-test-debug-info.sh" || exit 2
# A reused .build drops its build outputs when a binary target's headers change.
# shellcheck source=scripts/ci/swiftpm-binary-module-guard.sh
source "$script_dir/swiftpm-binary-module-guard.sh" || exit 2
debug_info_args=(${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"})
# The run's evidence (the test list, the filters, each suite's log and status)
# lives in the package's own checkout, not in the temp dir. On macOS a bare
# `mktemp -d` ignores TMPDIR and always uses the account's per-user temp dir
# (/var/folders/.../T), so a fleet step's own TMPDIR never applied, and a host
# disk cleaner sweeps that dir by idle time. Under disk pressure it removed a
# folder nothing had written for an hour; a 63-minute cold build writes nothing
# here between the list starting and finishing, so the step built and then ran
# no tests ("filters.txt: No such file or directory"). tmp-*/ is git-ignored,
# the EXIT trap removes it, and a warm slot's `git clean -x` removes a killed
# run's. A package folder that cannot take it (read-only) falls back to mktemp.
evidence_dir=""
if evidence_parent="$(cd "$package_path" 2>/dev/null && pwd -P)"; then
  evidence_dir="$(mktemp -d "$evidence_parent/tmp-swift-suites.XXXXXX" 2>/dev/null)" || evidence_dir=""
fi
[ -n "$evidence_dir" ] || evidence_dir="$(mktemp -d)"
trap 'rm -rf "$evidence_dir"' EXIT
# Fleet ci-steps check the ref out with every submodule deinitialized: populate
# the ones this package reaches through local dependencies (vendor/bonsplit),
# never the rest (ghostty).
if repo_root="$(git -C "$package_path" rev-parse --show-toplevel 2>/dev/null)"; then
  empty_submodules=()
  while IFS= read -r submodule; do
    [ -n "$(ls -A "$repo_root/$submodule" 2>/dev/null)" ] || empty_submodules+=("$submodule")
  done < <(python3 "$script_dir/swift_package_submodules.py" "$repo_root" "$package_path")
  if [ "${#empty_submodules[@]}" -gt 0 ]; then
    echo "Populating submodules this package reaches: ${empty_submodules[*]}" >&2
    git -C "$repo_root" submodule update --init --depth 1 -- "${empty_submodules[@]}" >&2
  fi
fi
# Fixed-cost profile: `phase NAME` ends the running phase and starts NAME, and
# prints "ci-phase <name> <seconds>s" for the one it ended; `phase` with no
# name ends the last one. phase_table prints them all (the step log is the
# only record a fleet step keeps of where its time went).
phase_name="" phase_started=$SECONDS phase_rows=()
echo "ci-phase start $(date -u +%Y-%m-%dT%H:%M:%SZ)"
phase() {
  if [ -n "$phase_name" ]; then
    phase_rows+=("$(printf '%-14s %5ss' "$phase_name" "$((SECONDS - phase_started))")")
    echo "ci-phase $phase_name $((SECONDS - phase_started))s"
  fi
  phase_name="${1:-}" phase_started=$SECONDS
}
phase_table() {
  phase
  echo "Fixed-cost phases (seconds, total ${SECONDS}s):"
  printf '  %s\n' ${phase_rows[@]+"${phase_rows[@]}"}
}
pkg_rel=""
if [ -n "${repo_root:-}" ]; then
  abs_repo="$(cd "$repo_root" 2>/dev/null && pwd -P || true)"
  abs_pkg="$(cd "$package_path" 2>/dev/null && pwd -P || true)"
  if [ -n "$abs_repo" ] && [ -n "$abs_pkg" ] && [[ "$abs_pkg" == "$abs_repo"/* ]]; then
    pkg_rel="${abs_pkg#"$abs_repo"/}"
  fi
fi
prism_suite_check() {
  local state_path="$1" hits_path="$2"
  shift 2
  [ "$#" -gt 0 ] || return 0
  if [ -f "$script_dir/run_with_timeout.py" ]; then
    CMUX_NEXT_TUI_TREE_PATH="$caller_tui_tree_path" \
      python3 "$script_dir/run_with_timeout.py" --timeout-seconds 15 -- \
      python3 -I "$script_dir/reuse_package_results.py" --suite-check \
      --repo "$repo_root" --package "$pkg_rel" \
      --state "$state_path" --hits-out "$hits_path" \
      --suite-config debug \
      --suite-debug-info "${CMUX_SWIFT_TEST_DEBUG_INFO:-}" \
      --suite-index-store "${CMUX_SWIFT_TEST_INDEX_STORE:-}" \
      --suite-sanitize "" \
      --overlay-scope swift-testing-suites \
      "$@" || : > "$hits_path"
  else
    CMUX_NEXT_TUI_TREE_PATH="$caller_tui_tree_path" \
      python3 -I "$script_dir/reuse_package_results.py" --suite-check \
      --repo "$repo_root" --package "$pkg_rel" \
      --state "$state_path" --hits-out "$hits_path" \
      --suite-config debug \
      --suite-debug-info "${CMUX_SWIFT_TEST_DEBUG_INFO:-}" \
      --suite-index-store "${CMUX_SWIFT_TEST_INDEX_STORE:-}" \
      --suite-sanitize "" \
      --overlay-scope swift-testing-suites \
      "$@" || : > "$hits_path"
  fi
}
prism_prechecked=0
prism_hit_suites=()
prism_state_file="$evidence_dir/prism-suite-state.json"
prism_hits_file="$evidence_dir/prism-suite-hits.txt"
if [ "$admission" -eq 0 ] && [ "${#only_suites[@]}" -gt 0 ] && [ "$shard_count" -eq 1 ] \
  && [ -n "$pkg_rel" ] && [ -f "$script_dir/reuse_package_results.py" ]; then
  prism_filter_args=()
  for name in "${only_suites[@]}"; do
    prism_filter_args+=(--filter "$name")
  done
  prism_suite_check "$prism_state_file" "$prism_hits_file" "${prism_filter_args[@]}"
  prism_prechecked=1
  if [ -s "$prism_hits_file" ]; then
    prism_remaining=()
    for name in "${only_suites[@]}"; do
      if grep -qxF -- "$name" "$prism_hits_file"; then
        prism_hit_suites+=("$name")
      else
        prism_remaining+=("$name")
      fi
    done
    if [ "${#prism_remaining[@]}" -eq 0 ] && [ "${#prism_hit_suites[@]}" -gt 0 ]; then
      phase_table
      echo "Swift test suites: ${#prism_hit_suites[@]} passed, 0 failed (${#prism_hit_suites[@]} cached via prismd)"
      for name in "${prism_hit_suites[@]}"; do
        echo "  PASS $name (prismd)"
      done
      exit 0
    fi
    if [ "${#prism_hit_suites[@]}" -gt 0 ]; then
      only_suites=("${prism_remaining[@]}")
    fi
  fi
fi
# The cmux-next web bundles are build output (cx-vn5) that the package reads at
# test time: without them AgentPaneView.init returns nil and the pane suites crash.
# Overlap web-bundles (6-44 s) with swiftpm_binary_module_guard (prefetch + resolve)
# and targeted-build target discovery: ensure-web-bundles.sh writes only under
# Sources/.../Resources and cloud-ts/out, never touching Package.swift, .build/, or
# the SwiftPM artifact cache, and is joined right before swift build starts.
web_bundles_job=""
web_bundles_log="$evidence_dir/web-bundles.log"
web_bundles_status_file="$evidence_dir/web-bundles.status"
web_bundles_seconds_file="$evidence_dir/web-bundles.seconds"
case "$(cd "$package_path" && pwd -P)" in
  */Packages/macOS/CmuxNext)
    (
      wb_started=$SECONDS
      wb_status=0
      (cd "$script_dir/../.." && "${CMUX_ENSURE_WEB_BUNDLES:-scripts/ci/ensure-web-bundles.sh}")         < /dev/null > "$web_bundles_log" 2>&1 || wb_status=$?
      printf "%s\n" "$wb_status" > "$web_bundles_status_file"
      printf "%s\n" "$((SECONDS - wb_started))" > "$web_bundles_seconds_file"
    ) &
    web_bundles_job=$!
    # The live-daemon suites find this tree's hosted cmux-tui through
    # `pin-cmux-tui.sh path` (about 60 git processes, 7-10 s) and fetch a
    # missing build (20-50 s for an unpublished tree), once in every suite
    # process. Resolve and fetch once for the run, in the background while
    # the suites are listed; the tests read CMUX_NEXT_TUI_TREE_PATH and
    # never fetch again. They never wait for an unpublished tree.
    if [ -z "${CMUX_NEXT_TUI_TREE_PATH:-}" ] && [ "${CMUX_NEXT_SKIP_TUI_TREE:-0}" != 1 ]; then
      (
        cd "$script_dir/../.." || exit 0
        export CMUX_TUI_TREE_WAIT_SECONDS="${CMUX_TUI_TREE_WAIT_SECONDS:-0}"
        pin="${CMUX_PIN_CMUX_TUI:-scripts/cmux-next/pin-cmux-tui.sh}"
        tree_path="$(bash "$pin" path 2>/dev/null)" || exit 0
        if [ -n "$tree_path" ] && [ ! -x "$tree_path" ] && ! bash "$pin" fetch >&2; then
          # The head's own tree publishes late (or never, for an unmerged PR head).
          # A head that changes no cmux-tui input tests the newest published tree,
          # as PR CI does; one that does change it skips the live-daemon suites.
          if key="$(bash "$pin" fallback-key)" && [ -n "$key" ] \
              && CMUX_TUI_TREE_KEY="$key" bash "$pin" fetch >&2; then
            tree_path="$(CMUX_TUI_TREE_KEY="$key" bash "$pin" path 2>/dev/null)" || exit 0
            printf '%s' "$key" > "$evidence_dir/tui-tree-key"
            echo "This head changes no cmux-tui input and its tree is not published; the live-daemon suites use the newest published tree $key." >&2
          else
            echo "pin-cmux-tui.sh fetch failed; the live-daemon suites will skip." >&2
          fi
        fi
        printf '%s' "$tree_path" > "$evidence_dir/tui-tree-path"
      ) &
      tree_path_job=$!
    fi
    ;;
esac
# Keep process-global test state inside one suite. Some packages otherwise
# finish every assertion but leave the aggregate Swift Testing runner waiting.
# A warm fleet slot keeps .build between steps; name the commit it last built,
# so a long "warm" build shows how far the tree moved since.
built_ref_file="$package_path/.build/.cmux-ci-built-ref"
if [ -f "$built_ref_file" ]; then
  previous_ref="$(cat "$built_ref_file")"
  changed="$(git diff --name-only "$previous_ref" HEAD -- 2>/dev/null | wc -l | tr -d ' ')" || changed='?'
  echo "ci-phase .build last built at ${previous_ref:0:12}; ${changed:-?} files differ from HEAD"
else
  echo "ci-phase .build has no earlier build of this script (cold or first use)"
fi
phase build-and-list
# Overlap static target discovery (reads Package.swift + Tests/ only, never .build/)
# with swiftpm_binary_module_guard and web-bundles.
targeted_targets_job=""
targeted_targets_file="$evidence_dir/targeted-targets.txt"
if [ "${#only_suites[@]}" -gt 0 ] \
  && [ "$(uname -s)" != Linux ] \
  && [ "${CMUX_SWIFT_SUITE_TARGETED_BUILD:-1}" != 0 ] \
  && [ -f "$package_path/Package.swift" ] \
  && [ -f "$script_dir/swift_static_suites.py" ] \
  && grep -q -- '--exact-suites' "$script_dir/swift_static_suites.py" 2>/dev/null; then
  python3 "$script_dir/swift_static_suites.py" targets --exact-suites "$package_path" "${only_suites[@]}" \
    > "$targeted_targets_file" 2>/dev/null < /dev/null &
  targeted_targets_job=$!
fi
swiftpm_binary_module_guard "$package_path" || {
  rc=$?
  [ -z "$targeted_targets_job" ] || { kill "$targeted_targets_job" 2>/dev/null || true; wait "$targeted_targets_job" 2>/dev/null || true; }
  exit "$rc"
} # 75: fetch failed, no test ran
# On Xcode 27+ SwiftBuild (*/out/Products/*), when CMUX_SWIFT_TEST_SUITES names a strict
# subset of the package's .testTarget(s), build only those target(s) via `swift build --target`
# instead of compiling and listing all 96 test targets in CmuxNext, then discover tests directly
# from only the built .xctest bundle(s) via run_swift_test_bundle.py --list.
targeted_build=0
targeted_targets=()
targeted_bundle_args=()
targeted_xctest_tool=""
targeted_xctest_helper=""
targeted_testing_helper=""
targeted_platform_path=""
targeted_sdk_path=""
bin_path=""
if [ -n "$targeted_targets_job" ]; then
  wait "$targeted_targets_job" || true
  if [ -f "$targeted_targets_file" ]; then
    while IFS= read -r target_name; do
      [ -n "$target_name" ] && targeted_targets+=("$target_name")
    done < "$targeted_targets_file"
  fi
  if [ "${#targeted_targets[@]}" -gt 0 ]; then
    bin_path="$(swiftpm_cached_bin_path "$package_path" ${debug_info_args[@]+"${debug_info_args[@]}"} 2>/dev/null || true)"
    if [[ "$bin_path" == */out/Products/* ]]; then
      (xcrun --find swift-test > "$evidence_dir/.xcrun-swift-test" 2>/dev/null || true) &
      (xcrun --find xctest > "$evidence_dir/.xcrun-xctest" 2>/dev/null || true) &
      (xcrun --sdk macosx --show-sdk-platform-path > "$evidence_dir/.xcrun-platform" 2>/dev/null || true) &
      (xcrun --sdk macosx --show-sdk-path > "$evidence_dir/.xcrun-sdk" 2>/dev/null || true) &
      wait
      swift_test_bin="$(cat "$evidence_dir/.xcrun-swift-test" 2>/dev/null || true)"
      targeted_xctest_tool="$(cat "$evidence_dir/.xcrun-xctest" 2>/dev/null || true)"
      targeted_platform_path="$(cat "$evidence_dir/.xcrun-platform" 2>/dev/null || true)"
      targeted_sdk_path="$(cat "$evidence_dir/.xcrun-sdk" 2>/dev/null || true)"
      if [ -n "$swift_test_bin" ]; then
        targeted_xctest_helper="$(dirname "$swift_test_bin")/../libexec/swift/pm/swiftpm-xctest-helper"
        targeted_testing_helper="$(dirname "$swift_test_bin")/../libexec/swift/pm/swiftpm-testing-helper"
      fi
      if [ -x "$targeted_xctest_tool" ] && [ -x "$targeted_xctest_helper" ] && [ -x "$targeted_testing_helper" ] \
        && [ -d "$targeted_platform_path" ] \
        && grep -q -- '"--list"' "$script_dir/run_swift_test_bundle.py" 2>/dev/null; then
        targeted_build=1
      fi
    fi
  fi
fi

if [ -n "$web_bundles_job" ]; then
  wb_wait_started=$SECONDS
  wait "$web_bundles_job" || true
  wb_wait_elapsed=$((SECONDS - wb_wait_started))
  wb_total_elapsed="$(cat "$web_bundles_seconds_file" 2>/dev/null || echo "$wb_wait_elapsed")"
  wb_status="$(cat "$web_bundles_status_file" 2>/dev/null || echo 1)"
  [ ! -f "$web_bundles_log" ] || cat "$web_bundles_log"
  echo "ci-phase web-bundles ${wb_total_elapsed}s (wait ${wb_wait_elapsed}s)"
  phase_rows+=("$(printf '%-14s %5ss' "web-bundles" "$wb_wait_elapsed")")
  if [ "$wb_status" -ne 0 ]; then
    exit "$wb_status"
  fi
fi

build_log="$evidence_dir/build.log"
skip_update_args=()
if [ "${CMUX_SWIFTPM_SKIP_UPDATE:-1}" != 0 ] && [ -f "$package_path/Package.resolved" ]; then
  skip_update_args=(--skip-update)
fi
if [ "$targeted_build" -eq 1 ]; then
  warm_all_tests_ready() {
    local min_n="${CMUX_SWIFT_SUITE_WARM_BUILD_TESTS_MIN_TARGETS:-4}"
    local target declared_count=0
    [[ "$min_n" =~ ^[1-9][0-9]*$ ]] || return 1
    [ "${#targeted_targets[@]}" -ge "$min_n" ] || return 1
    [ -d "$bin_path" ] || return 1
    while IFS= read -r target; do
      [ -n "$target" ] || continue
      [ -d "$bin_path/$target.xctest" ] || return 1
      declared_count=$((declared_count + 1))
    done < <(python3 scripts/ci/swift_static_suites.py test-targets "$package_path" 2>/dev/null || true)
    [ "$declared_count" -gt 0 ]
  }
  build_targeted_targets_individually() {
    local t s=0 idx=0 total="${#targeted_targets[@]}" fw_snapshot=""
    : > "$build_log"
    for t in "${targeted_targets[@]}"; do
      idx=$((idx + 1))
      echo "Building target $t ($package_path)"
      swift build --target "$t" ${debug_info_args[@]+"${debug_info_args[@]}"} ${skip_update_args[@]+"${skip_update_args[@]}"} --package-path "$package_path" < /dev/null 2>&1 \
        | tee -a "$build_log" || {
          s=$?
          [ -z "$fw_snapshot" ] || rm -rf "$fw_snapshot"
          return "$s"
        }
      if [ "$total" -gt 1 ] && [ "$idx" -lt "$total" ]; then
        [ -n "$fw_snapshot" ] || fw_snapshot="$(swiftpm_mk_fw_snapshot_dir "$bin_path")"
        swiftpm_snapshot_frameworks "$bin_path" "$fw_snapshot"
      fi
    done
    if [ -n "$fw_snapshot" ]; then
      swiftpm_restore_frameworks "$bin_path" "$fw_snapshot"
      rm -rf "$fw_snapshot"
    fi
    return 0
  }
  build_targeted_targets() {
    if warm_all_tests_ready; then
      echo "Warm slot has all test bundles for $package_path: collapsing ${#targeted_targets[@]} targeted builds into one swift build --build-tests"
      : > "$build_log"
      if swift build --build-tests ${debug_info_args[@]+"${debug_info_args[@]}"} ${skip_update_args[@]+"${skip_update_args[@]}"} --package-path "$package_path" < /dev/null 2>&1 \
          | tee "$build_log"; then
        return 0
      fi
      echo "::warning title=Warm --build-tests fallback::$package_path: single-pass --build-tests failed; falling back to ${#targeted_targets[@]} targeted build(s)"
    fi
    build_targeted_targets_individually
  }
  echo "Targeted Swift test build (${#targeted_targets[@]} target(s): ${targeted_targets[*]}) for ${#only_suites[@]} suite(s)."
  build_status=0
  build_targeted_targets || build_status=$?
  if [ "$build_status" -ne 0 ] && swiftpm_unverified_build "$package_path/.build"; then
    if swiftpm_manifest_missing_dep_failure "$build_log" && ! swiftpm_stale_module_failure "$build_log"; then
      echo "::error title=Missing Package.swift dependency::$package_path: SwiftBuild reported an undeclared target dependency; skipping clean rebuild because purging .build cannot fix Package.swift" >&2
    else
      echo "::warning title=Unfinished warm build::$package_path: the build failed on the .build an unfinished step left; building again from clean outputs"
      swiftpm_purge_build_outputs "$package_path/.build"
      swiftpm_binary_module_guard "$package_path" || exit $? # 75: fetch failed, no test ran
      build_status=0
      build_targeted_targets || build_status=$?
    fi
  elif [ "$build_status" -ne 0 ] && swiftpm_stale_module_failure "$build_log"; then
    echo "::warning title=Stale precompiled module::$package_path: the warm build read a stale explicit module; building again from clean outputs"
    swiftpm_purge_build_outputs "$package_path/.build"
    swiftpm_binary_module_guard "$package_path" || exit $? # 75: fetch failed, no test ran
    build_status=0
    build_targeted_targets || build_status=$?
  fi
  [ "$build_status" -eq 0 ] || exit "$build_status"
  for target_name in "${targeted_targets[@]}"; do
    if [ -d "$bin_path/$target_name.xctest" ]; then
      targeted_bundle_args+=(--bundle "$bin_path/$target_name.xctest")
    else
      targeted_build=0
      targeted_bundle_args=()
      echo "::warning title=Targeted build fallback::$package_path: $target_name.xctest not found in $bin_path; falling back to swift test list"
      break
    fi
  done
fi

if [ "$targeted_build" -ne 1 ]; then
  run_swift_test_list() {
    : > "$build_log"
    { swift test list ${debug_info_args[@]+"${debug_info_args[@]}"} ${skip_update_args[@]+"${skip_update_args[@]}"} --package-path "$package_path" 2>&1 1>&3 3>&- \
      | tee "$build_log" >&2; } 3> "$evidence_dir/discovered-tests.txt"
  }
  list_status=0
  run_swift_test_list || list_status=$?
  if [ "$list_status" -ne 0 ] && swiftpm_unverified_build "$package_path/.build"; then
    if swiftpm_manifest_missing_dep_failure "$build_log" && ! swiftpm_stale_module_failure "$build_log"; then
      echo "::error title=Missing Package.swift dependency::$package_path: SwiftBuild reported an undeclared target dependency; skipping clean rebuild because purging .build cannot fix Package.swift" >&2
    else
      # The build failed on the .build an unfinished step left: once more from clean outputs, as a cold slot would do.
      echo "::warning title=Unfinished warm build::$package_path: the build failed on the .build an unfinished step left; building again from clean outputs"
      swiftpm_purge_build_outputs "$package_path/.build"
      swiftpm_binary_module_guard "$package_path" || exit $? # 75: fetch failed, no test ran
      list_status=0
      run_swift_test_list || list_status=$?
    fi
  elif [ "$list_status" -ne 0 ] && swiftpm_stale_module_failure "$build_log"; then
    echo "::warning title=Stale precompiled module::$package_path: the warm build read a stale explicit module; building again from clean outputs"
    swiftpm_purge_build_outputs "$package_path/.build"
    swiftpm_binary_module_guard "$package_path" || exit $? # 75: fetch failed, no test ran
    list_status=0
    run_swift_test_list || list_status=$?
  fi
  [ "$list_status" -eq 0 ] || exit "$list_status"
fi
[ ! -d "$package_path/.build" ] || git rev-parse HEAD > "$built_ref_file" 2>/dev/null || true
rm -f "$package_path/.build/.cmux-ci-unverified"

if [ "$targeted_build" -eq 1 ]; then
  # Discover both XCTest and Swift Testing cases directly from the built target
  # bundles, in parallel with string catalog compilation.
  python3 "$script_dir/run_swift_test_bundle.py" --list "${targeted_bundle_args[@]}" \
    --xctest-helper "$targeted_xctest_helper" --helper "$targeted_testing_helper" \
    --platform "$targeted_platform_path" --sdk "$targeted_sdk_path" \
    --out "$evidence_dir/discovered-tests.txt" --xctest-out "$evidence_dir/xctest-tests.txt" \
    < /dev/null &
  bundle_list_job=$!
  catalog_status=0
  if [ -n "$(find "$package_path/Sources" -name '*.xcstrings' -print -quit 2>/dev/null)" ]; then
    phase catalogs
    compile_catalogs="${CMUX_COMPILE_STRING_CATALOGS:-$script_dir/../cmux-next/compile-string-catalogs.sh}"
    (cd "$package_path" && CMUX_SWIFT_BIN_PATH="$bin_path" "$compile_catalogs") || catalog_status=$?
  fi
  phase bundle-list
  bundle_list_status=0
  wait "$bundle_list_job" || bundle_list_status=$?
  if [ "$bundle_list_status" -ne 0 ]; then
    echo "error: run_swift_test_bundle.py --list exited $bundle_list_status" >&2
    exit "$bundle_list_status"
  fi
  if [ "$catalog_status" -ne 0 ]; then
    echo "error: the string catalog compile exited $catalog_status" >&2
    exit "$catalog_status"
  fi
  phase filters
  python3 "$script_dir/require_swift_test_execution.py" \
    --list-filters "$evidence_dir/discovered-tests.txt" > "$evidence_dir/filters.txt"
  if [ -n "${tree_path_job:-}" ]; then
    phase tui-tree-wait
    wait "$tree_path_job" || true
    tree_path="$(cat "$evidence_dir/tui-tree-path" 2>/dev/null || true)"
    [ -z "$tree_path" ] || export CMUX_NEXT_TUI_TREE_PATH="$tree_path"
    # Suites that ask pin-cmux-tui.sh for acpmux or the daemon get the same tree.
    tree_key="$(cat "$evidence_dir/tui-tree-key" 2>/dev/null || true)"
    [ -z "$tree_key" ] || export CMUX_TUI_TREE_KEY="$tree_key"
  fi
  if [ "$direct" -eq 1 ]; then
    bundle_args=("${targeted_bundle_args[@]}")
    xctest_tool="$targeted_xctest_tool"
    testing_helper="$targeted_testing_helper"
    platform_path="$targeted_platform_path"
    sdk_path="$targeted_sdk_path"
    package_dir="$(cd "$package_path" && pwd -P)"
    echo "Running suites directly from $((${#bundle_args[@]} / 2)) test bundle(s) in $bin_path (CMUX_SWIFT_TEST_DIRECT=1, targeted)."
  else
    echo "Running suites via swift test --skip-build --test-product from ${#targeted_targets[@]} targeted test bundle(s) in $bin_path (CMUX_SWIFT_TEST_DIRECT=0, targeted)."
  fi
else
  phase filters
  python3 "$script_dir/require_swift_test_execution.py" \
    --list-filters "$evidence_dir/discovered-tests.txt" > "$evidence_dir/filters.txt"
  bin_path=""
  if [ "$direct" -eq 1 ]; then
    # The build products folder, asked once: the catalog compile below gets it
    # and asks SwiftPM nothing, so it runs beside the XCTest list.
    phase bin-path
    bin_path="$(swiftpm_cached_bin_path "$package_path" ${debug_info_args[@]+"${debug_info_args[@]}"})"
    # Which listed tests are XCTest (the rest are Swift Testing), in the
    # background while the catalogs compile (hq11 2026-10-09: 7-17 s and 5-12 s
    # one after the other).
    swift test list ${debug_info_args[@]+"${debug_info_args[@]}"} ${skip_update_args[@]+"${skip_update_args[@]}"} --package-path "$package_path" --skip-build --disable-swift-testing \
      > "$evidence_dir/xctest-tests.txt" < /dev/null &
    xctest_list_job=$!
  elif [ "$(uname -s)" != Linux ]; then
    # Resolve bin_path once so compile-string-catalogs.sh and per-suite
    # `--test-product` lookup reuse it without spawning swift build per suite.
    candidate_bin_path="$(swiftpm_cached_bin_path "$package_path" ${debug_info_args[@]+"${debug_info_args[@]}"} 2>/dev/null || true)"
    if [[ "$candidate_bin_path" == /* ]] && [ -d "$candidate_bin_path" ]; then
      bin_path="$candidate_bin_path"
    fi
  fi
  # swift build copies String Catalogs into the resource bundles uncompiled; without
  # the compiled <lang>.lproj tables, localization suites fail (cmux-next.yml and
  # package-test-lane.sh run the same step after their build).
  catalog_status=0
  if [ -n "$(find "$package_path/Sources" -name '*.xcstrings' -print -quit 2>/dev/null)" ]; then
    phase catalogs
    compile_catalogs="${CMUX_COMPILE_STRING_CATALOGS:-$script_dir/../cmux-next/compile-string-catalogs.sh}"
    (cd "$package_path" && CMUX_SWIFT_BIN_PATH="$bin_path" "$compile_catalogs") || catalog_status=$?
  fi
  if [ -n "${xctest_list_job:-}" ]; then
    phase xctest-list
    xctest_list_status=0
    wait "$xctest_list_job" || xctest_list_status=$?
    if [ "$xctest_list_status" -ne 0 ]; then
      echo "error: swift test list --disable-swift-testing exited $xctest_list_status" >&2
      exit "$xctest_list_status"
    fi
  fi
  if [ "$catalog_status" -ne 0 ]; then
    echo "error: the string catalog compile exited $catalog_status" >&2
    exit "$catalog_status"
  fi
  if [ -n "${tree_path_job:-}" ]; then
    phase tui-tree-wait
    wait "$tree_path_job" || true
    tree_path="$(cat "$evidence_dir/tui-tree-path" 2>/dev/null || true)"
    [ -z "$tree_path" ] || export CMUX_NEXT_TUI_TREE_PATH="$tree_path"
    # Suites that ask pin-cmux-tui.sh for acpmux or the daemon get the same tree.
    tree_key="$(cat "$evidence_dir/tui-tree-key" 2>/dev/null || true)"
    [ -z "$tree_key" ] || export CMUX_TUI_TREE_KEY="$tree_key"
  fi
  if [ "$direct" -eq 1 ]; then
    # Everything else the suites need from the toolchain, resolved once: the
    # test bundles, and the two runners with the platform paths SwiftPM sets.
    # SwiftPM 6.3 builds one bundle for the package; SwiftPM 6.4 (Xcode 27)
    # builds one per test target, and run_swift_test_bundle.py picks each
    # test's bundle by its module name.
    phase direct-tools
    bundle_args=()
    for candidate in "$bin_path"/*.xctest; do
      [ -d "$candidate" ] && bundle_args+=(--bundle "$candidate")
    done
    if [ "${#bundle_args[@]}" -eq 0 ]; then
      echo "error: no .xctest bundle in $bin_path to run directly (set CMUX_SWIFT_TEST_DIRECT=0 to use swift test)." >&2
      exit 1
    fi
    (xcrun --find xctest > "$evidence_dir/.xcrun-xctest" 2>/dev/null || true) &
    (xcrun --find swift-test > "$evidence_dir/.xcrun-swift-test" 2>/dev/null || true) &
    (xcrun --sdk macosx --show-sdk-platform-path > "$evidence_dir/.xcrun-platform" 2>/dev/null || true) &
    (xcrun --sdk macosx --show-sdk-path > "$evidence_dir/.xcrun-sdk" 2>/dev/null || true) &
    wait
    xctest_tool="$(cat "$evidence_dir/.xcrun-xctest" 2>/dev/null || true)"
    direct_swift_test="$(cat "$evidence_dir/.xcrun-swift-test" 2>/dev/null || true)"
    [ -n "$xctest_tool" ] && [ -n "$direct_swift_test" ] || {
      echo "error: xcrun could not locate xctest or swift-test (set CMUX_SWIFT_TEST_DIRECT=0 to use swift test)." >&2
      exit 1
    }
    testing_helper="$(dirname "$direct_swift_test")/../libexec/swift/pm/swiftpm-testing-helper"
    platform_path="$(cat "$evidence_dir/.xcrun-platform" 2>/dev/null || true)"
    sdk_path="$(cat "$evidence_dir/.xcrun-sdk" 2>/dev/null || true)"
    [ -n "$platform_path" ] && [ -n "$sdk_path" ] || {
      echo "error: xcrun could not locate macOS SDK paths (set CMUX_SWIFT_TEST_DIRECT=0 to use swift test)." >&2
      exit 1
    }
    for tool in "$xctest_tool" "$testing_helper"; do
      if [ ! -x "$tool" ]; then
        echo "error: $tool is not executable; cannot run suites directly (set CMUX_SWIFT_TEST_DIRECT=0 to use swift test)." >&2
        exit 1
      fi
    done
    package_dir="$(cd "$package_path" && pwd -P)"
    echo "Running suites directly from $((${#bundle_args[@]} / 2)) test bundle(s) in $bin_path (CMUX_SWIFT_TEST_DIRECT=1)."
  fi
fi

# Run every suite, so one early failure or hang does not hide the rest, then
# list each suite's result and exit with the first failure's status (first in
# suite order, whatever order the suites finish in).
phase suites
if [ "${#only_suites[@]}" -gt 0 ]; then
  # A filter is ^Target\.Suite/ (require_swift_test_execution.py --list-filters);
  # its plain name is Target.Suite.
  : > "$evidence_dir/named-filters.txt"
  for name in "${only_suites[@]}"; do
    matched=0
    while IFS= read -r filter; do
      plain="${filter#^}"
      plain="${plain%/}"
      plain="${plain//\\/}"
      if [ "$plain" = "$name" ] || [ "${plain#*.}" = "$name" ]; then
        grep -qxF -- "$filter" "$evidence_dir/named-filters.txt" || echo "$filter" >> "$evidence_dir/named-filters.txt"
        matched=1
      fi
    done < "$evidence_dir/filters.txt"
    if [ "$matched" -eq 0 ]; then
      echo "CMUX_SWIFT_TEST_SUITES names $name, which is not a suite of $package_path" >&2
      exit 2
    fi
  done
  mv "$evidence_dir/named-filters.txt" "$evidence_dir/filters.txt"
  echo "CMUX_SWIFT_TEST_SUITES: $(wc -l < "$evidence_dir/filters.txt" | tr -d ' ') suite(s)"
fi
suites=()
position=0
while IFS= read -r suite; do
  [ -n "$suite" ] || continue
  if [ $((position % shard_count + 1)) -eq "$shard_index" ]; then
    suites+=("$suite")
  fi
  position=$((position + 1))
done < <(if [ "$shard_count" -eq 1 ]; then cat "$evidence_dir/filters.txt"; else LC_ALL=C sort -u "$evidence_dir/filters.txt"; fi)
suite_count=${#suites[@]}
if [ -n "${CMUX_SWIFT_TEST_SHARD:-}" ]; then
  echo "Swift test shard $shard_index/$shard_count: $suite_count of $position suites"
fi
if [ "$admission" -eq 0 ] && [ "$prism_prechecked" -eq 0 ] && [ "$suite_count" -gt 0 ] \
  && [ -n "$pkg_rel" ] && [ -f "$script_dir/reuse_package_results.py" ]; then
  prism_filter_args=()
  for suite in "${suites[@]}"; do
    plain="${suite#^}"
    plain="${plain%/}"
    plain="${plain//\\/}"
    prism_filter_args+=(--filter "$plain")
  done
  prism_suite_check "$prism_state_file" "$prism_hits_file" "${prism_filter_args[@]}"
  if [ -s "$prism_hits_file" ]; then
    prism_remaining_suites=()
    for suite in "${suites[@]}"; do
      plain="${suite#^}"
      plain="${plain%/}"
      plain="${plain//\\/}"
      if grep -qxF -- "$plain" "$prism_hits_file"; then
        prism_hit_suites+=("$suite")
      else
        prism_remaining_suites+=("$suite")
      fi
    done
    suites=(${prism_remaining_suites[@]+"${prism_remaining_suites[@]}"})
    suite_count=${#suites[@]}
  fi
fi

# attempt_suite SUITE EXECUTION_LOG SINK...: one watchdog-guarded swift test of
# SUITE. The output replaces EXECUTION_LOG (the --log check reads the last
# attempt) and goes through the SINK command (the suite log, and the console
# when suites run one at a time). Exits with the watchdog's status.
attempt_suite() {
  local suite="$1" execution="$2"
  shift 2
  # stdin from /dev/null keeps the child off the caller's input; 3>&- keeps the
  # scheduler's completion pipe out of the test processes. On a stall the
  # watchdog names the tests still running, samples them, and also kills
  # swiftpm-testing-helper, which runs in its own process group.
  local command
  if [ "$direct" -eq 1 ]; then
    command=(python3 "$script_dir/run_swift_test_bundle.py"
      "${bundle_args[@]}" --xctest "$xctest_tool" --helper "$testing_helper"
      --platform "$platform_path" --sdk "$sdk_path" --cwd "$package_dir"
      --tests "$evidence_dir/discovered-tests.txt" --xctest-tests "$evidence_dir/xctest-tests.txt"
      --filter "$suite")
  else
    # On Xcode 27+ SwiftBuild (one `.xctest` per test target), pass
    # `--test-product <Target>` so `swift test --skip-build` starts only this
    # suite's bundle instead of all 96 test bundles (151-216 s overhead/suite)
    # and works cleanly after targeted `swift build --target` builds.
    local product_args=() runner_mode_args=() product_name="" plain_suite plain_suite_clean candidate_target
    plain_suite="${suite#^}"
    plain_suite="${plain_suite//\\/}"
    plain_suite_clean="${plain_suite%/}"
    candidate_target="${plain_suite%%.*}"
    if [ "$candidate_target" != "$plain_suite" ] && [[ "$candidate_target" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] \
      && [ -n "${bin_path:-}" ] && [ -d "$bin_path/$candidate_target.xctest" ]; then
      product_name="$candidate_target"
    elif [ -f "$script_dir/swift_test_product.py" ]; then
      product_name="$(python3 "$script_dir/swift_test_product.py" "$package_path" "$suite" 2>/dev/null || true)"
    fi
    [ -z "$product_name" ] || product_args=(--test-product "$product_name")
    # When bundle discovery already classified XCTest vs Swift Testing cases (targeted
    # mode), skip launching the unused test runner framework in `swift test --skip-build`.
    if [ -f "$evidence_dir/discovered-tests.txt" ] && [ -f "$evidence_dir/xctest-tests.txt" ] \
      && [ -n "$plain_suite_clean" ]; then
      local total_cases=0 xctest_cases=0
      total_cases="$(awk -v p="${plain_suite_clean}/" 'index($0, p) == 1 { n++ } END { print n + 0 }' "$evidence_dir/discovered-tests.txt")"
      xctest_cases="$(awk -v p="${plain_suite_clean}/" 'index($0, p) == 1 { n++ } END { print n + 0 }' "$evidence_dir/xctest-tests.txt")"
      if [ "$total_cases" -gt 0 ]; then
        if [ "$xctest_cases" -eq 0 ]; then
          runner_mode_args=(--disable-xctest)
        elif [ "$xctest_cases" -eq "$total_cases" ]; then
          runner_mode_args=(--disable-swift-testing)
        fi
      fi
    fi
    command=(swift test ${debug_info_args[@]+"${debug_info_args[@]}"} ${skip_update_args[@]+"${skip_update_args[@]}"}
      --package-path "$package_path" --skip-build
      ${product_args[@]+"${product_args[@]}"} ${runner_mode_args[@]+"${runner_mode_args[@]}"}
      ${lock_args[@]+"${lock_args[@]}"} --filter "$suite")
  fi
  python3 "$script_dir/hung_test_watchdog.py" \
    --timeout-seconds "$suite_timeout_seconds" --stall-seconds "$stall_seconds" \
    --label "$suite" \
    -- "${command[@]}" \
    < /dev/null 3>&- 2>&1 | tee "$execution" | "$@"
}

# run_suite INDEX SINK...: run suite INDEX with one retry on a timeout, then the
# execution check, and write its status to suite-INDEX.status. Admission mode
# repeats without retries and stops this suite at its first failure. Always returns 0.
run_suite() {
  local index="$1"
  shift
  local suite="${suites[$index]}"
  local execution="$evidence_dir/suite-$index.execution.log"
  local suite_status=0 started=$SECONDS
  local repetition repetition_started passed=0
  for ((repetition = 1; repetition <= repetitions; repetition++)); do
    repetition_started=$SECONDS
    attempt_suite "$suite" "$execution" "$@" || suite_status=$?
    # --ignore-lock skips the scratch lock, but `swift test --skip-build` still
    # opens .build/build.db (SQLite); when another suite's process holds it,
    # SwiftPM gives up before any test runs ("database is locked", then "no tests
    # found"). That is contention, not a result: try again, at most 3 times.
    local locked_retries=0
    while [ "$admission" -eq 0 ] && [ "$suite_status" -ne 0 ] && [ "$locked_retries" -lt 3 ] \
      && grep -Fq 'unable to attach DB' "$execution" && grep -Fq 'database is locked' "$execution"; do
      locked_retries=$((locked_retries + 1))
      echo "SwiftPM build database was locked by another suite; retrying $suite ($locked_retries/3)." | "$@"
      suite_status=0
      attempt_suite "$suite" "$execution" "$@" || suite_status=$?
    done
    if [ "$admission" -eq 0 ] && [ "$suite_status" -eq 124 ]; then
      echo "Swift test suite timed out; retrying $suite once." | "$@"
      suite_status=0
      attempt_suite "$suite" "$execution" "$@" || suite_status=$?
    fi
    if [ "$suite_status" -eq 0 ]; then
      rm -f "$evidence_dir/suite-$index.skips"
      python3 "$script_dir/require_swift_test_execution.py" --log "$execution" --skip-report "$evidence_dir/suite-$index.skips" 2>&1 | "$@" \
        || suite_status=$?
    fi
    if [ "$admission" -eq 1 ]; then
      echo "ci-repeat $suite $repetition/$repetitions exit=$suite_status seconds=$((SECONDS - repetition_started))" | "$@"
    fi
    [ "$suite_status" -eq 0 ] || break
    passed=$((passed + 1))
  done
  if [ "$admission" -eq 1 ]; then
    echo "Swift admission $suite: $passed/$repetitions passed (no retries)" | "$@"
  fi
  echo "$((SECONDS - started))" > "$evidence_dir/suite-$index.seconds"
  echo "$suite_status" > "$evidence_dir/suite-$index.status"
}

if [ "$suite_count" -eq 0 ]; then
  :
elif [ "$suite_jobs" -eq 1 ]; then
  # One at a time: stream each suite's output as it runs.
  for ((index = 0; index < suite_count; index++)); do
    echo "swift test $package_path --skip-build --filter ${suites[$index]}"
    run_suite "$index" cat
  done
else
  echo "Running $suite_count Swift test suites, $suite_jobs at a time; each suite's output prints when it finishes."
  # Each finished suite writes its index to this pipe; the scheduler reads it,
  # prints that suite's whole log under its header, and starts the next suite.
  # Opened read-write so neither side blocks on open (bash 3.2 has no wait -n).
  mkfifo "$evidence_dir/finished"
  exec 3<>"$evidence_dir/finished"
  next=0 running=0 done_count=0
  while [ "$done_count" -lt "$suite_count" ]; do
    while [ "$running" -lt "$suite_jobs" ] && [ "$next" -lt "$suite_count" ]; do
      (
        run_suite "$next" tee -a "$evidence_dir/suite-$next.log" > /dev/null \
          || echo 1 > "$evidence_dir/suite-$next.status"
        echo "$next" >&3
      ) &
      next=$((next + 1))
      running=$((running + 1))
    done
    IFS= read -r finished <&3
    running=$((running - 1))
    done_count=$((done_count + 1))
    finished_status="$(cat "$evidence_dir/suite-$finished.status" 2>/dev/null || echo 1)"
    finished_seconds="$(cat "$evidence_dir/suite-$finished.seconds" 2>/dev/null || echo '?')"
    echo "swift test $package_path --skip-build --filter ${suites[$finished]}" \
      "($done_count/$suite_count, exit $finished_status, ${finished_seconds}s)"
    cat "$evidence_dir/suite-$finished.log" 2>/dev/null || true
  done
  wait
  exec 3>&-
fi

first_failure=0
results=()
for cached_suite in ${prism_hit_suites[@]+"${prism_hit_suites[@]}"}; do
  results+=("PASS $cached_suite (prismd)")
done
prism_clean_passed=()
for ((index = 0; index < suite_count; index++)); do
  suite="${suites[$index]}"
  suite_status="$(cat "$evidence_dir/suite-$index.status" 2>/dev/null || echo 1)"
  if [ "$suite_status" -eq 0 ]; then
    results+=("PASS $suite")
    ran=0 skipped=0
    if [ -s "$evidence_dir/suite-$index.skips" ]; then
      read -r ran skipped < "$evidence_dir/suite-$index.skips" || { ran=0; skipped=0; }
    fi
    if [ "$ran" -gt 0 ] && [ "$skipped" -eq 0 ]; then
      plain="${suite#^}"
      plain="${plain%/}"
      plain="${plain//\\/}"
      prism_clean_passed+=("$plain")
    fi
  else
    [ "$first_failure" -ne 0 ] || first_failure="$suite_status"
    if [ "$suite_status" -eq 124 ]; then
      results+=("FAIL (timed out) $suite")
    else
      results+=("FAIL (exit $suite_status) $suite")
    fi
  fi
done
if [ "$admission" -eq 0 ] && [ -s "$prism_state_file" ] && [ -n "$pkg_rel" ] \
  && [ -f "$script_dir/reuse_package_results.py" ] && [ "${#prism_clean_passed[@]}" -gt 0 ]; then
  prism_record_names=()
  if [ "$prism_prechecked" -eq 1 ]; then
    for name in "${only_suites[@]}"; do
      matched_total=0
      matched_clean=0
      for ((index = 0; index < suite_count; index++)); do
        suite="${suites[$index]}"
        plain="${suite#^}"
        plain="${plain%/}"
        plain="${plain//\\/}"
        if [ "$plain" = "$name" ] || [ "${plain#*.}" = "$name" ]; then
          matched_total=$((matched_total + 1))
          suite_status="$(cat "$evidence_dir/suite-$index.status" 2>/dev/null || echo 1)"
          ran=0 skipped=0
          if [ "$suite_status" -eq 0 ] && [ -s "$evidence_dir/suite-$index.skips" ]; then
            read -r ran skipped < "$evidence_dir/suite-$index.skips" || { ran=0; skipped=0; }
          fi
          if [ "$suite_status" -eq 0 ] && [ "$ran" -gt 0 ] && [ "$skipped" -eq 0 ]; then
            matched_clean=$((matched_clean + 1))
          fi
        fi
      done
      if [ "$matched_total" -gt 0 ] && [ "$matched_total" -eq "$matched_clean" ]; then
        prism_record_names+=("$name")
      fi
    done
  else
    prism_record_names=("${prism_clean_passed[@]}")
  fi
  if [ "${#prism_record_names[@]}" -gt 0 ]; then
    CMUX_NEXT_TUI_TREE_PATH="$caller_tui_tree_path" \
      python3 -I "$script_dir/reuse_package_results.py" \
      --repo "$repo_root" --state "$prism_state_file" --suite-record "${prism_record_names[@]}" >/dev/null 2>&1 || true
  fi
fi

failed=0
for result in ${results[@]+"${results[@]}"}; do
  [[ "$result" == PASS* ]] || failed=$((failed + 1))
done
phase_table
if [ "${#prism_hit_suites[@]}" -gt 0 ]; then
  echo "Swift test suites: $(( ${#results[@]} - failed )) passed, $failed failed (${#prism_hit_suites[@]} cached via prismd)"
else
  echo "Swift test suites: $(( ${#results[@]} - failed )) passed, $failed failed"
fi
for result in ${results[@]+"${results[@]}"}; do
  echo "  $result"
done
exit "$first_failure"
