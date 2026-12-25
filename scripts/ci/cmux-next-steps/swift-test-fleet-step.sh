#!/usr/bin/env bash
# cmux-next.yml "cmux-next swift test" as one build-fleet step (`cmux-ci run --script`, from a fresh checkout
# of the commit on a fleet Mac the controller admits by its capacity ledger), so the job's runner only waits.
# Leo, 2026-11-29 (paraphrased): single-label runners must stop taking over entire Macs; follow CI v2 /
# RFD 0030 (a runner is a slot that routes steps to machines granted by capacity).
#
# It runs the job's own steps, in the job's order, with the same scripts and limits:
#   sidebar layout reducer cargo test, bundle-server-helper script tests, web bundles
#   (scripts/ci/ensure-web-bundles.sh), swift build --build-tests, string catalogs, the main-thread-heavy
#   finder, the broad pass, spilled shards, commit-boundary audit, main-thread-heavy suites,
#   control tests, CLI parity, state-resource regressions.
# Not here, so the workflow only routes a run here when they do not apply: the generated-files fold
# (path_route generated_host == swift-test), the same-inputs reuse lookup and the artifact uploads.
#
# Inputs (env, passed with `cmux-ci run --env`): SWIFT_TARGETS, SWIFT_FILTER, SWIFT_PRIORITY_FILTER,
# LAYOUT_REDUCER (1 runs the cargo test), CMUX_CI_XCODE_APP, CMUX_CI_REQUIRED_MACOS_SDK_MAJOR, SWIFT_SUITES_ONLY.
# SWIFT_SUITES_ONLY=1 (a pull request into feat-cmux-next; docs/ci/cmux-next-workflow-notes/2026-12-06-pr-swift-suites.md):
# build the package's tests and run only SWIFT_PRIORITY_FILTER, the suites the change touches or names; no broad pass,
# no script tests and none of the fixed regression passes, which the tip suite after the merge keeps.
# Exit 0 only when every step that ran passed; the summary names each step and its exit.
set -uo pipefail

root="$(git rev-parse --show-toplevel)"
cd "$root"
work="${RUNNER_TEMP:-}"
if [[ -z "$work" ]]; then
  work="$(mktemp -d "${TMPDIR:-/tmp}/swift-test-step.XXXXXX")"
fi
export RUNNER_TEMP="$work"
# The job's step scripts write GITHUB_ENV/GITHUB_OUTPUT; a fleet step has neither, so they go to files here
# and GITHUB_ENV is read back after each step, as Actions does between steps.
export GITHUB_ENV="${GITHUB_ENV:-$work/github-env}" GITHUB_OUTPUT="${GITHUB_OUTPUT:-$work/github-output}"
export GITHUB_STEP_SUMMARY="${GITHUB_STEP_SUMMARY:-$work/summary.md}"
: >>"$GITHUB_ENV"; : >>"$GITHUB_OUTPUT"
export SWIFT_TARGETS="${SWIFT_TARGETS:-}" SWIFT_FILTER="${SWIFT_FILTER:-}" SWIFT_PRIORITY_FILTER="${SWIFT_PRIORITY_FILTER:-}"
export CMUX_NEXT_MAIN_THREAD_HEAVY="${CMUX_NEXT_MAIN_THREAD_HEAVY:-}"
# The job's own acpmux home, so a test's daemon never meets the host's.
export ACPMUX_HOME="$work/acpmux-home" ACPMUX_SOCKET=""
rm -rf "$ACPMUX_HOME" && mkdir -m 700 "$ACPMUX_HOME"
# A GUI session on this Mac: the job asked for it on a mini (CMUX_TEST_REQUIRE_GUI=1), so do the same when
# the step's user has one; without one the GUI suites skip, as on a hosted runner.
if launchctl print "gui/$(id -u)" >/dev/null 2>&1; then
  export CMUX_TEST_REQUIRE_GUI=1
fi

load_env() {
  local line
  while IFS= read -r line; do
    [[ "$line" == *=* && "$line" != *"<<"* ]] && export "${line?}"
  done <"$GITHUB_ENV"
}

results=()
failed=0
# step NAME DIR TIMEOUT_MIN CMD...: run CMD in DIR under the job's per-step limit, record its exit, go on.
step() {
  local name="$1" dir="$2" minutes="$3" status=0 start
  shift 3
  start=$(date +%s)
  echo "::group::$name"
  if [[ -n "${CMUX_SWIFT_STEP_LOG:-}" ]]; then
    ( cd "$root/$dir" && exec "${timeout_cmd[@]}" $((minutes * 60)) "$@" ) 2>&1 | tee "$CMUX_SWIFT_STEP_LOG"
    local -a pipe_status=("${PIPESTATUS[@]}")
    status=${pipe_status[0]}
    if [[ "$status" -eq 0 ]]; then status=${pipe_status[1]}; fi
  else
    ( cd "$root/$dir" && exec "${timeout_cmd[@]}" $((minutes * 60)) "$@" ) || status=$?
  fi
  echo "::endgroup::"
  load_env
  results+=("$name: exit $status ($(( $(date +%s) - start ))s)")
  if [[ "$status" -ne 0 ]]; then
    failed=1
    echo "::error title=cmux-next swift test (fleet)::$name failed (exit $status)"
  fi
  return "$status"
}

# scripts/ci/timeout.sh: GNU timeout, gtimeout or a perl watchdog, so a Mac runner bounds the step the same way.
timeout_cmd=(bash "$root/scripts/ci/timeout.sh" --kill-after=30)

pkg=Packages/macOS/CmuxNext
# Bound the warm workspace's .build on every exit (pass, fail, early exit or a TERM), not only after a full run.
trap 'bash "$root/scripts/ci/swiftpm-build-cap.sh" "$root/$pkg" 24' EXIT

step "Select Xcode" . 5 ./scripts/select-ci-xcode.sh || { printf '%s\n' "${results[@]}"; exit 1; }

suites_only=""
[[ "${SWIFT_SUITES_ONLY:-}" == 1 ]] && suites_only=1
if [[ -n "$suites_only" && -z "$SWIFT_PRIORITY_FILTER" ]]; then
  echo "::error title=cmux-next swift test (fleet)::SWIFT_SUITES_ONLY=1 needs SWIFT_PRIORITY_FILTER (the changed suites)"
  printf '%s\n' "cmux-next swift test (fleet step):" "- SWIFT_PRIORITY_FILTER: exit 2 (0s)"
  exit 2
fi
if [[ -n "$suites_only" && -z "$SWIFT_TARGETS" ]]; then
  echo "::error title=cmux-next swift test (fleet)::SWIFT_SUITES_ONLY=1 needs SWIFT_TARGETS"
  printf '%s\n' "cmux-next swift test (fleet step):" "- SWIFT_TARGETS: exit 2 (0s)"
  exit 2
fi
if [[ -z "$suites_only" && "${LAYOUT_REDUCER:-1}" == 1 ]]; then
  step "Test sidebar layout reducer" cmux-tui 40 cargo test -p cmux-layout-reducer --locked || true
fi
[[ -n "$suites_only" ]] || step "Script tests (bundle-server-helper)" . 10 bash -e scripts/ci/cmux-next-steps/swift-test-script-tests-bundle-server-helper.sh || true
step "Web bundles" . 30 bash scripts/ci/ensure-web-bundles.sh || true

# Align debug-info, index-store, and CPU-budget flags with package-test-lane.sh and
# run-swift-testing-suites.sh so fleet Macs skip DWARF/dsymutil/index-store across all 55 test
# bundles and never invalidate a shared warm .build slot on flag mismatch.
swift_test_debug_info_args=()
if [[ -f "$root/scripts/ci/swift-test-debug-info.sh" ]]; then
  # shellcheck source=../swift-test-debug-info.sh
  source "$root/scripts/ci/swift-test-debug-info.sh"
  export CMUX_SWIFT_TEST_USE_DEBUG_INFO_ARGS=1
fi

if [[ -n "$SWIFT_TARGETS" ]]; then
  # Like the native job, use the package's test binaries and resource bundles only after they build.
  bash "$root/scripts/ci/swiftpm-build-cap.sh" "$root/$pkg" 18 24
  # In SWIFT_SUITES_ONLY=1 with scoped SWIFT_TARGETS (not "all"), build only the selected test
  # products (--product <Target>) and run them with --test-product <Target>, matching daemon-test
  # in cmux-next.yml so a PR touching 1 module does not compile and link all 55 CmuxNext test bundles.
  scoped_products=()
  if [[ -n "$suites_only" && "$SWIFT_TARGETS" != all ]]; then
    set -f
    # shellcheck disable=SC2206
    _candidates=( $SWIFT_TARGETS )
    set +f
    _all_valid=1
    for _p in ${_candidates[@]+"${_candidates[@]}"}; do
      if [[ "$_p" =~ ^[A-Za-z0-9_]+$ && -d "$root/$pkg/Tests/$_p" ]]; then
        scoped_products+=("$_p")
      else
        _all_valid=0
        break
      fi
    done
    if [[ "$_all_valid" != 1 || "${#scoped_products[@]}" -eq 0 ]]; then
      scoped_products=()
    fi
  fi
  build_ok=0
  if [[ "${#scoped_products[@]}" -eq 1 ]]; then
    step "Build package and tests" "$pkg" 60 swift build ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} --product "${scoped_products[0]}" && build_ok=1
  elif [[ "${#scoped_products[@]}" -gt 1 ]]; then
    step "Build package and tests" "$pkg" 60 bash -c 'set -euo pipefail; n="$1"; shift; args=(); while (( n > 0 )); do args+=("$1"); shift; n=$((n - 1)); done; for p in "$@"; do swift build ${args[@]+"${args[@]}"} --product "$p"; done'       bash "${#swift_test_debug_info_args[@]}" ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} "${scoped_products[@]}" && build_ok=1
  else
    # At 60 min a slow Mac's run ended 96% built, red with no test run (2026-12-24, step b5d67d8f). 100 fits the 135 min
    # swift-test-fleet-wait.sh waits in all; the native job gives this build no limit but its own 180.
    step "Build package and tests" "$pkg" 100 swift build --build-tests ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} && build_ok=1
  fi
  if [[ "$build_ok" -eq 1 ]]; then
    step "Compile string catalogs into the resource bundles" "$pkg" 10 ../../../scripts/cmux-next/compile-string-catalogs.sh || true
    if [[ -n "$suites_only" ]]; then
      # The suites the full pass runs in processes of their own (fresh-process CloudBringBack cases, the commit-boundary
      # audit, the main-thread-heavy suites) are left out of the shared run here; the tip suite runs them.
      step "Find the main-thread-heavy suites" . 5 bash -e scripts/ci/cmux-next-steps/swift-test-find-the-main-thread-heavy-suites.sh || true
      own="CloudBringBackTests|CommitBoundaryAppKitTests${CMUX_NEXT_MAIN_THREAD_HEAVY:+|$CMUX_NEXT_MAIN_THREAD_HEAVY}"
      priority_inventory="$work/swift-priority-discovery.txt"
      priority_log="$work/swift-priority-suites.log"
      # The suites none of whose tests ran. The change picked them, not a person, and a pull request cannot give its
      # job a display, so a display suite that did not run is no red; it is no pass either, so the title and the
      # summary say "not run".
      not_run_report="$work/swift-suites-not-run.txt"
      : >"$not_run_report"
      discover_ok=0
      if [[ "${#scoped_products[@]}" -gt 0 ]]; then
        step "Discover compiled Swift tests" "$pkg" 5           bash -c 'set -euo pipefail; out="$1"; n="$2"; shift 2; args=(); while (( n > 0 )); do args+=("$1"); shift; n=$((n - 1)); done; : > "$out"; for p in "$@"; do swift test list --skip-build ${args[@]+"${args[@]}"} --test-product "$p" >> "$out"; done'             bash "$priority_inventory" "${#swift_test_debug_info_args[@]}" ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} "${scoped_products[@]}" && discover_ok=1
      else
        step "Discover compiled Swift tests" "$pkg" 5           bash -c 'out="$1"; shift; swift test list --skip-build "$@" > "$out"' bash "$priority_inventory" ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} && discover_ok=1
      fi
      if [[ "$discover_ok" -eq 1 ]] &&
        step "Verify selected Swift suites exist" . 1 python3 -I scripts/ci/require_swift_test_execution.py \
          --list-filters "$priority_inventory" --require-priority-filter="$SWIFT_PRIORITY_FILTER" \
          --exclude-priority-filter="$own"; then
        if [[ "${#scoped_products[@]}" -gt 0 ]]; then
          # Run each built test product that owns at least one active matching test (SwiftPM
          # --test-product takes one product per swift test invocation).
          active_products=()
          while IFS= read -r _ap; do
            [[ -n "$_ap" ]] && active_products+=("$_ap")
          done < <(python3 -I -c 'import re, sys
inv, flt, skip = sys.argv[1], sys.argv[2], sys.argv[3]
prods = sys.argv[4:]
fre = re.compile(flt)
sre = re.compile(skip) if skip else None
seen = set()
with open(inv, encoding="utf-8", errors="replace") as fh:
    for line in fh:
        line = line.strip()
        if not line or not fre.search(line) or (sre and sre.search(line)):
            continue
        seen.add(line.split(".", 1)[0])
for p in ([p for p in prods if p in seen] or prods):
    print(p)
' "$priority_inventory" "$SWIFT_PRIORITY_FILTER" "$own" "${scoped_products[@]}")
          if [[ "${#active_products[@]}" -eq 0 ]]; then
            active_products=("${scoped_products[@]}")
          fi
          run_ok=0
          if [[ "${#active_products[@]}" -eq 1 ]]; then
            CMUX_SWIFT_STEP_LOG="$priority_log" CMUX_NEXT_TEST_HANG_SECONDS=1500 SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=1 \
              step "Run the changed Swift suites" "$pkg" 40 \
              ../../../scripts/cmux-next/swift-test-with-hang-sampler.sh ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} --skip-build --no-parallel \
              --test-product "${active_products[0]}" --filter "$SWIFT_PRIORITY_FILTER" --skip "$own" && run_ok=1
          else
            CMUX_SWIFT_STEP_LOG="$priority_log" CMUX_NEXT_TEST_HANG_SECONDS=1500 SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=1 \
              step "Run the changed Swift suites" "$pkg" 40 \
              bash -c 'set -euo pipefail; flt="$1"; skip="$2"; n="$3"; shift 3; args=(); while (( n > 0 )); do args+=("$1"); shift; n=$((n - 1)); done; status=0; for p in "$@"; do ../../../scripts/cmux-next/swift-test-with-hang-sampler.sh ${args[@]+"${args[@]}"} --skip-build --no-parallel --test-product "$p" --filter "$flt" --skip "$skip" || status=$?; done; exit "$status"' \
              bash "$SWIFT_PRIORITY_FILTER" "$own" "${#swift_test_debug_info_args[@]}" ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} "${active_products[@]}" && run_ok=1
          fi
          if [[ "$run_ok" -eq 1 ]]; then
            step "Verify changed Swift test execution" . 1 python3 -I scripts/ci/require_swift_test_execution.py \
              --log "$priority_log" --require-executed --not-run-report "$not_run_report" || true
          fi
        elif CMUX_SWIFT_STEP_LOG="$priority_log" CMUX_NEXT_TEST_HANG_SECONDS=1500 SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=1 \
          step "Run the changed Swift suites" "$pkg" 40 \
          ../../../scripts/cmux-next/swift-test-with-hang-sampler.sh ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} --skip-build --no-parallel \
          --filter "$SWIFT_PRIORITY_FILTER" --skip "$own"; then
          step "Verify changed Swift test execution" . 1 python3 -I scripts/ci/require_swift_test_execution.py \
            --log "$priority_log" --require-executed --not-run-report "$not_run_report" || true
        fi
      fi
      while IFS= read -r not_run; do
        results+=("$not_run")
        echo "::warning title=${not_run%% (*}::cmux-next swift test (fleet): $not_run"
      done <"$not_run_report"
    else  # the broad pass and the fixed regression passes, as the job runs them
    step "Find the main-thread-heavy suites" . 5 bash -e scripts/ci/cmux-next-steps/swift-test-find-the-main-thread-heavy-suites.sh || true
    CMUX_NEXT_TEST_HANG_SECONDS=1500 SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=1 \
      step "Run package tests (changed suites first, then selected targets)" "$pkg" 40 \
      bash -e ../../../scripts/ci/cmux-next-steps/swift-test-package-tests.sh || true
    if [[ -f "$work/cmux-next-spilled-shards.json" ]]; then
      deadline=$(( $(date +%s) + 1680 ))
      SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=1 step "Run package test shards the broad pass spilled" "$pkg" 30 \
        python3 ../../../scripts/cmux-next/swift-test-shards.py spilled --from "$work/cmux-next-spilled-shards.json" \
        --wrapper ../../../scripts/cmux-next/swift-test-with-hang-sampler.sh --deadline "$deadline" || true
    fi
    app=0; control=0; daemon=0
    [[ "$SWIFT_TARGETS" == all || "$SWIFT_TARGETS" == *CmuxNextAppTests* ]] && app=1
    [[ "$app" == 1 || "$SWIFT_TARGETS" == *CmuxNextControlTests* ]] && control=1
    [[ "$SWIFT_TARGETS" == all || "$SWIFT_TARGETS" == *CmuxNextDaemonTests* ]] && daemon=1
    sampler=../../../scripts/cmux-next/swift-test-with-hang-sampler.sh
    if [[ "$app" == 1 ]]; then
      CMUX_NEXT_TEST_HANG_SECONDS=300 step "Run the commit-boundary audit in its own process" "$pkg" 10 \
        "$sampler" ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} --skip-build --no-parallel --filter CommitBoundaryAppKitTests || true
    fi
    if [[ -n "${CMUX_NEXT_MAIN_THREAD_HEAVY:-}" ]]; then
      step "Run main-thread-heavy suites in their own process" "$pkg" 60 \
        bash -e ../../../scripts/ci/cmux-next-steps/swift-test-run-main-thread-heavy-suites-in-their-own-process.sh || true
    fi
    if [[ "$control" == 1 ]]; then
      CMUX_NEXT_TEST_HANG_SECONDS=900 \
        MAIN_THREAD_HOLDERS='CmuxNextControlTests\.(MainThreadWatchdogPolicyTests|MainThreadWatchdogTests|MainThreadWatchdogTaskWakeTests|MainTaskBoardSpanTests|ActionBudgetSpanTests|ControlLaneTests|MainFrameBudgetTests|MainActorWorkQueueTests|HangEpisode[A-Za-z]*Tests|ActionBatchTests|ActionRunCreatedTests|TerminalStartDeadlineTests)\b' \
        step "Run control package tests and callback regressions" "$pkg" 20 \
        bash -e ../../../scripts/ci/cmux-next-steps/swift-test-run-control-package-tests-and-callback-regressions.sh || true
      CMUX_NEXT_TEST_HANG_SECONDS=480 step "Run CLI parity tests" "$pkg" 10 \
        "$sampler" ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} --skip-build --no-parallel --filter CLISurfaceParityTests || true
    fi
    if [[ "$daemon" == 1 ]]; then
      CMUX_NEXT_TEST_HANG_SECONDS=480 step "Run state-resource regressions" "$pkg" 10 \
        "$sampler" ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} --skip-build --no-parallel --filter BranchStateResourcesTests || true
    fi
    fi
  fi
fi

# The tests' daemon records its PID in its home (acpmux daemon.rs writes daemon.pid): end it and its
# children by that PID, not by a name match that could reach another job's daemon.
if [[ -s "$ACPMUX_HOME/daemon.pid" ]]; then
  acpmux_pid="$(tr -dc '0-9' < "$ACPMUX_HOME/daemon.pid")"
  if [[ -n "$acpmux_pid" ]]; then
    pkill -P "$acpmux_pid" 2>/dev/null || true
    kill "$acpmux_pid" 2>/dev/null || true
  fi
fi
rm -rf "$ACPMUX_HOME"
echo "cmux-next swift test (fleet step):"
printf -- '- %s\n' "${results[@]}"
exit "$failed"
