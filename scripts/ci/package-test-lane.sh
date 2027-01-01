#!/usr/bin/env bash
# The swift-package-tests lane of ci-macos.yml as one script, so the same code
# runs on a GitHub runner and as a fleet ci-step (`cmux-ci run`, hq#794) from a
# fresh checkout of the commit on a mini.
#
# Usage: package-test-lane.sh [run|select|packages|ghostty-sha]
#          [--event[=]NAME] [--full-suite[=]true|false]
#
#   run       (default) select, then set up what the selection needs (Xcode,
#             GhosttyKit.xcframework) and run the package tests.
#   select    choose the packages. Under Actions it writes the step outputs
#             (selected_packages, selected_count, needs_ghosttykit,
#             changed_files) to GITHUB_OUTPUT.
#   packages  run the packages listed in the file SELECTED_PACKAGES.
#   prebuild-one PACKAGE LOG
#             build PACKAGE and its tests into LOG; the packages phase runs
#             several of these at once before its serial test pass.
#   probe-host  print this Mac's iOS simulator host readiness and exit, changing
#             nothing (simctl may start CoreSimulatorService): one `probe-host
#             KEY=VALUE` line each for host, os, ram_gib, work_volume_free_gib and
#             work_volume_total_gib (the step's checkout volume), xcode_apps,
#             xcode_select, developer_dir, xcodebuild, runtime_builds and simslim,
#             then `xcrun simctl runtime list`. hq's ios-simulators role records the
#             runtime builds it shows (mini-fleet.json ios_simulator_observed)
#             for minis an operator cannot reach over SSH:
#               cmux-ci run --class light --script scripts/ci/package-test-lane.sh \
#                 --ref SHA --arg probe-host --target-worker HOST --pin-strict
#   ghostty-sha  print the GhosttyKit revision a download would use (empty
#             when a ghostty submodule checkout provides it).
#   suite PACKAGE_DIR FILTER[,FILTER...] [FILTER[,FILTER...]...]
#             a lane's focused gate: select Xcode (CMUX_CI_XCODE_APP), fetch
#             GhosttyKit when the package names it, build PACKAGE_DIR (a
#             Packages/ path) with its tests ONCE, then run `swift test
#             --skip-build --filter FILTER` for each filter in turn under the
#             hang watchdog. Filters come as comma lists, separate arguments,
#             or both. A failing suite does not stop the ones after it; the
#             summary lists every suite and the step fails when any failed. A
#             filter that runs no test fails, and so does one whose tests all
#             skipped or that skipped any for a missing same-tree cmux-tui
#             ("no result", never excused as a base red). The watchdog limits apply to
#             each suite (CMUX_SWIFT_PACKAGE_TEST_TIMEOUT_SECONDS, 900 s), so N
#             suites can take N times that; cmux-ci's --timeout covers the step.
#             Lanes: cmux-ci run --class light --script
#             scripts/ci/package-test-lane.sh --ref SHA --arg=suite
#             --arg=Packages/macOS/CmuxNext --arg=SuiteA,SuiteB,SuiteC
#             --env CMUX_CI_XCODE_APP=/Applications/Xcode_27.2.app
#             each:WORD (macOS) is every suite whose name holds WORD, each in
#             its own `swift test` process: `--arg=each:Sidebar` for the
#             whole-Sidebar run, which as one `--filter Sidebar` process
#             started about 250 GUI tests at once and stalled (2026-11-15).
#   compile-tests MERGE_BASE_SHA|--all [--skip-package=DIR ...]
#             compile, without running, the test targets this commit's change
#             can break: scripts/ci/compile_test_plan.py over `git diff
#             MERGE_BASE_SHA HEAD` (the CmuxNext test targets that depend on a
#             changed target, and the lane's packages whose sources or path
#             dependencies changed). fleet-test-compile.yml runs it on pull
#             requests as an advisory check (fleet/compile-check compiles only
#             the app, which links no test target: #23360, #23163). Exit 0
#             when every planned target compiled (or none was
#             planned), 1 after "compile-tests: a test target did not
#             compile", anything else when there is no verdict. The marker is
#             printed as soon as a target fails, so a later package's setup
#             failure (any exit) never hides an earlier compile failure.
#             --all plans from every tracked path when the batch has no base.
#             --skip-package=DIR leaves that package out of the plan
#             (compile_test_plan.py --skip-package).
#
# --event and --full-suite default to EVENT_NAME and FULL_SUITE. Run from the
# repository root; every helper path is relative to it.
set -euo pipefail

# probe-host (see the usage above): read-only, so it runs before any setup and
# never fails on a missing tool; each line is `probe-host KEY=VALUE`.
if [ "${1:-}" = probe-host ]; then
  probe() { printf 'probe-host %s=%s\n' "$1" "$2"; }
  have() { command -v "$1" >/dev/null 2>&1; }
  probe host "$(hostname -s 2>/dev/null || hostname)"
  probe os "$(sw_vers -productVersion 2>/dev/null || uname -sr)"
  if have sysctl && mem=$(sysctl -n hw.memsize 2>/dev/null); then
    probe ram_gib "$(( mem / 1073741824 ))"
  elif [ -r /proc/meminfo ]; then
    probe ram_gib "$(awk '/^MemTotal:/ {printf "%d", $2 / 1048576}' /proc/meminfo)"
  else
    probe ram_gib unknown
  fi
  probe work_volume_free_gib "$(df -Pk . 2>/dev/null | awk 'NR == 2 {printf "%d", $4 / 1048576}')"
  probe work_volume_total_gib "$(df -Pk . 2>/dev/null | awk 'NR == 2 {printf "%d", $2 / 1048576}')"
  probe xcode_apps "$(cd /Applications 2>/dev/null && ls -d Xcode*.app 2>/dev/null | tr '\n' ' ' || true)"
  probe xcode_select "$(xcode-select -p 2>/dev/null || echo none)"
  probe developer_dir "${DEVELOPER_DIR:-unset}"
  # Capture, then flatten: a tool that prints and then fails keeps one line.
  first_line() { local v; v=$("$@" 2>/dev/null) && [ -n "$v" ] && printf '%s' "$v" | tr '\n' ' ' || printf unreadable; }
  if have xcodebuild; then probe xcodebuild "$(first_line xcodebuild -version)"; else probe xcodebuild none; fi
  if have xcrun && json=$(xcrun simctl list -j runtimes 2>/dev/null); then
    probe runtime_builds "$(printf '%s' "$json" | python3 -c 'import json, sys
print(" ".join(r["buildversion"] + ("" if r.get("isAvailable") else "(unavailable)") for r in json.load(sys.stdin).get("runtimes", [])))' 2>/dev/null || echo unreadable)"
    echo "probe-host simctl runtime list:"
    xcrun simctl runtime list 2>&1 | sed 's/^/  /' || true
  else
    probe runtime_builds none
  fi
  simslim=/Users/Shared/cmux-build-fleet/tools/bin/simslim
  if [ -x "$simslim" ]; then
    probe simslim "$(first_line "$simslim" --version)"
  else
    probe simslim missing
  fi
  exit 0
fi

phase=run
case "${1:-}" in
  run|select|packages|ghostty-sha) phase="$1"; shift ;;
  prebuild-one) phase="$1"; prebuild_package="$2"; prebuild_log="$3"; shift 3 ;;
  compile-tests)
    phase="$1"
    compile_usage="usage: package-test-lane.sh compile-tests MERGE_BASE_SHA|--all [--skip-package=DIR ...]"
    compile_base="${2:-}"
    if [ "$compile_base" != --all ] && ! [[ "$compile_base" =~ ^[0-9a-f]{40}$ ]]; then
      echo "$compile_usage" >&2
      exit 2
    fi
    shift 2
    compile_skip=()
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --skip-package=?*) compile_skip+=(--skip-package "${1#--skip-package=}"); shift ;;
        *) echo "$compile_usage: unknown argument $1" >&2; exit 2 ;;
      esac
    done
    ;;
  suite)
    phase="$1"; suite_package="${2:-}"; kit_package=cmux-next-ios/CmuxMobileKit
    if [ "$#" -lt 3 ]; then
      echo "usage: package-test-lane.sh suite PACKAGE_DIR FILTER[,FILTER...] [FILTER...]" >&2; exit 2
    fi
    # A Packages/ path inside the checkout (or the iPhone app's kit, cmux-next-ios/CmuxMobileKit), and filters that
    # are not options. The kit had no Mac route but the simulator class (one Mac, a queue of 200 on 2026-11-24) and
    # its GitHub job's macOS runner label, so its PRs' new tests waited hours; its macOS suites run here.
    if { ! [[ "$suite_package" =~ ^Packages/[A-Za-z0-9_][A-Za-z0-9_./-]*$ ]] && [ "$suite_package" != "$kit_package" ]; } \
      || [[ "$suite_package" == *..* ]] || [ ! -f "$suite_package/Package.swift" ]; then
      echo "package-test-lane.sh: suite needs a package directory under Packages/, or $kit_package (got '$suite_package')" >&2; exit 2
    fi
    shift 2
    suite_filters=()
    for suite_arg in "$@"; do
      if [[ "$suite_arg" == *$'\n'* ]]; then
        echo "package-test-lane.sh: a suite filter has a newline (got '$suite_arg')" >&2; exit 2
      fi
      # Split on commas, keeping empty fields so "A,,B" and "A," are refused.
      IFS=, read -r -a suite_parts < <(printf '%s\n' "$suite_arg,")
      for suite_filter in ${suite_parts[@]+"${suite_parts[@]}"}; do
        if ! [[ "$suite_filter" =~ ^[A-Za-z0-9_][A-Za-z0-9_./:-]*$ ]]; then
          echo "package-test-lane.sh: suite needs test filters such as SuiteA,SuiteB (got '$suite_arg')" >&2; exit 2
        fi
        # A trailing '.' or '/' (`CmuxNextAppTests.`, copied from the route's
        # regex) matches no test, so the step built everything for nothing.
        case "$suite_filter" in
          *.|*/)
            echo "package-test-lane.sh: suite filter '$suite_filter' ends with '${suite_filter: -1}'; pass the target name (CmuxNextAppTests) or Target.Suite/test" >&2; exit 2 ;;
          each:*)
            if ! [[ "$suite_filter" =~ ^each:[A-Za-z0-9_]+$ ]]; then
              echo "package-test-lane.sh: each: takes one word of a suite name, such as each:Sidebar (got '$suite_filter')" >&2; exit 2
            fi ;;
        esac
        suite_filters+=("$suite_filter")
      done
    done
    set --
    ;;
esac
# Swift Testing runs many test cases at once (up to twice the core count).
# The CmuxNext full run then oversubscribes the main actor: on 2026-10-04 a
# queued main-actor reload waited 55 s, past test deadlines. Cap the width at
# the physical core count unless the caller set one. The variable is
# experimental in swift-testing and is ignored by a toolchain without it.
if [ -z "${SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH:-}" ]; then
  _swt_cpus="$(sysctl -n hw.physicalcpu 2>/dev/null || nproc 2>/dev/null || echo 4)"
  if [[ "${CMUX_CI_CPU_BUDGET:-}" =~ ^[1-9][0-9]*$ ]] && [ "$CMUX_CI_CPU_BUDGET" -lt "$_swt_cpus" ]; then
    _swt_cpus="$CMUX_CI_CPU_BUDGET"
  fi
  SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH="$_swt_cpus"
  export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH
  unset _swt_cpus
fi
if [ "$phase" = suite ]; then
  echo "Swift Testing configured width: SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=$SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH"
fi
event="${EVENT_NAME:-}"
full_suite="${FULL_SUITE:-false}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --event) event="$2"; shift 2 ;;
    --event=*) event="${1#*=}"; shift ;;
    --full-suite) full_suite="$2"; shift 2 ;;
    --full-suite=*) full_suite="${1#*=}"; shift ;;
    *) echo "package-test-lane.sh: unknown argument $1" >&2; exit 2 ;;
  esac
done

# Crash program phase 3 (plans/cmux-next/crash-elimination.md section 7):
# CMUX_SWIFT_SANITIZE=address|thread|undefined builds and tests under that
# sanitizer, in its own scratch folder so it never mixes with a normal build.
case "${CMUX_SWIFT_SANITIZE:-}" in
  ""|address|thread|undefined) ;;
  *) echo "package-test-lane.sh: CMUX_SWIFT_SANITIZE must be address, thread or undefined (got '$CMUX_SWIFT_SANITIZE')" >&2; exit 2 ;;
esac

# A sanitizer runtime adds a C personality routine, and the Rust static libraries the app
# links bring their own: ld's compact unwind encodes at most three ("Too many personality
# routines", CmuxNext under thread, 2026-10-09). The test binary keeps DWARF unwind instead.
sanitize_link_flags=(-Xlinker -no_compact_unwind)

# CMUX_SWIFT_TEST_DEBUG_INFO (dwarf|none): debug info of the test builds; the
# builds and the test runs below share it (scripts/ci/swift-test-debug-info.sh).
# shellcheck source=scripts/ci/swift-test-debug-info.sh
source "$(dirname "${BASH_SOURCE[0]}")/swift-test-debug-info.sh" || exit 2
# Mark this checkout safe for git via env rather than mutating shared ~/.gitconfig
# (concurrent lanes or parallel tests racing on ~/.gitconfig.lock exit 255).
_lane_safe_dir="$(pwd -P)"
_git_cfg_n="${GIT_CONFIG_COUNT:-0}"
case "$_git_cfg_n" in
  ''|*[!0-9]*) _git_cfg_n=0 ;;
esac
export "GIT_CONFIG_KEY_${_git_cfg_n}=safe.directory"
export "GIT_CONFIG_VALUE_${_git_cfg_n}=${_lane_safe_dir}"
export "GIT_CONFIG_COUNT=$((_git_cfg_n + 1))"
# A reused .build drops its build outputs when a binary target's headers
# change (CCmuxAppFFI or GhosttyNextKit pin): scripts/ci/swiftpm-binary-module-guard.sh.
# shellcheck source=scripts/ci/swiftpm-binary-module-guard.sh
source "$(dirname "${BASH_SOURCE[0]}")/swiftpm-binary-module-guard.sh" || exit 2

lane_script="${BASH_SOURCE[0]}"
work="${RUNNER_TEMP:-}"
if [ -z "$work" ]; then
  work="$(mktemp -d -t package-test-lane.XXXXXX)"
fi

output() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "$1" >> "$GITHUB_OUTPUT"
  fi
}

# The selection needs the commit's first parent. A GitHub checkout fetches
# depth 2; a fleet step's worktree may be shallow, so fetch the parent there.
ensure_parent() {
  if git rev-parse -q --verify 'HEAD^1^{commit}' >/dev/null || [ "${GITHUB_ACTIONS:-}" = true ]; then
    return 0
  fi
  local remote
  remote="$(git remote get-url origin 2>/dev/null || echo https://github.com/manaflow-ai/cmux.git)"
  # Depth 2 only in a shallow checkout: in a full clone --depth writes
  # .git/shallow and truncates history for every worktree sharing it.
  local depth=()
  [ "$(git rev-parse --is-shallow-repository)" = true ] && depth=(--depth=2)
  git fetch --no-recurse-submodules --no-tags --no-write-fetch-head ${depth[@]+"${depth[@]}"} "$remote" "$(git rev-parse HEAD)" || true
}

# A package whose manifest names GhosttyKit.xcframework has a binaryTarget on
# the xcframework at the repository root: the lane downloads it first, and its
# `swift test` may exit 1 on a cosmetic binaryTarget diagnostic (test_package).
references_ghosttykit() {
  local dir
  dir="$(find Packages -mindepth 2 -maxdepth 2 -type d -name "$1" -print -quit)"
  [ -n "$dir" ] && grep -q 'GhosttyKit\.xcframework' "$dir/Package.swift" 2>/dev/null
}

# A same-repository pull request run (the workflow sets CMUX_PACKAGE_REUSE=1)
# keys each selected package's test inputs (scripts/ci/package_input_key.py)
# and, unless it is the full suite, drops the packages whose key passed on an
# earlier run of this branch (scripts/ci/reuse_package_results.py). The select
# step looks once; the run step selects again and drops the same packages.
# record_passed publishes the keys that pass for the next run to reuse.
package_keys="$work/package-input-keys.json"
reused_packages="$work/reused-packages.txt"
reuse_package_results() {
  [ "${CMUX_PACKAGE_REUSE:-0}" = 1 ] && [ -s "$selected" ] || return 0
  if [ ! -f "$package_keys" ] && ! python3 scripts/ci/package_input_key.py --packages-file "$selected" \
      --extra "xcode=${CMUX_CI_XCODE_APP:-}" --extra "macos=$(sw_vers -productVersion 2>/dev/null || true)" \
      --output "$package_keys"; then
    rm -f "$package_keys"
    return 0
  fi
  if [ "${CMUX_PACKAGE_REUSE:-0}" = 1 ] && [ "$full_suite" != "true" ] && [ "$event" = "pull_request" ]; then
    if [ ! -f "$reused_packages" ]; then
      python3 scripts/ci/reuse_package_results.py --repository "${GITHUB_REPOSITORY:-}" \
        --branch "${CMUX_PACKAGE_REUSE_BRANCH:-}" --current-run-id "${GITHUB_RUN_ID:-0}" \
        --selected "$selected" --keys "$package_keys" --reused "$reused_packages" --repo . \
        --overlay-scope package-test-lane || : > "$reused_packages"
    fi
    grep -vxF -f "$reused_packages" "$selected" > "$selected.remaining" || true
    mv "$selected.remaining" "$selected"
  fi
}

# record_passed PACKAGE...: write the input keys of these packages (each passed
# here or was reused) as passed-packages.json for the workflow to publish, and
# fail-open seed local prismd L1 Action Cache for cross-branch/commit reuse.
record_passed() {
  [ "$#" -gt 0 ] || return 0
  local prism_keys="${PACKAGE_INPUT_KEYS_FILE:-$package_keys}"
  if [ -f "$prism_keys" ] && [ -f scripts/ci/reuse_package_results.py ]; then
    python3 -I scripts/ci/reuse_package_results.py --keys "$prism_keys" --repo . --overlay-scope package-test-lane --record-packages "$@" >/dev/null 2>&1 || true
  fi
  [ -f "$package_keys" ] || return 0
  local directory="$work/passed-packages"
  mkdir -p "$directory"
  python3 - "$package_keys" "$directory/passed-packages.json" "$@" <<'PY'
import json, sys
keys = json.load(open(sys.argv[1], encoding="utf-8"))
passed = {package: keys[package] for package in sys.argv[3:] if package in keys}
json.dump(passed, open(sys.argv[2], "w", encoding="utf-8"), sort_keys=True)
PY
  output "passed_packages=$directory"
}

# The packages this lane tests whole when a pull request changes one of their inputs. A Swift test
# target no pull request check runs is listed with its reason in the swift-test-targets.json
# registry, which the Swift test coverage check reads (hq#11644); the rows after CmuxUpdater
# passed `suite` on an owned Mac at ccc9958672bf before they joined (CmuxChiefList at 777eb5a7d77f).
# Mac-only: a package whose tests pass on Linux runs in swift-linux-packages.yml (the list or a whole-package
# matrix group), never here as well. CmuxAuthRuntime and CmuxPhonePush run on Linux; the suites that
# compile only on Apple platforms run in auth-refresh-tests.yml on a Mac.
select_packages() {
  PACKAGES=(
    CmuxUpdater
    CmuxHomeRender
    CmuxMobileBilling
    CmuxMobileSupport
    CmuxMobileTunnel
    CmuxPushRegistration
    CmuxRemote
    CmuxVNCWebRTC
    GlassHost
    CmuxLiveCode
    CmuxAgentCursorKit
    CmuxTelemetryUplink
    CmuxSurfaceLatency
  )

  changed="$work/changed-files.txt"
  selected="$work/selected-packages.txt"
  if { [ "$event" = "pull_request" ] || [ "$event" = "merge_group" ]; } \
    && git diff --no-renames --name-only HEAD^1 HEAD > "$changed" 2>/dev/null; then
    output "changed_files=$changed"
    selection_args=(--changed-files "$changed")
    if [ "$full_suite" != "true" ]; then
      # Match the router's candidate filtering even for mixed PRs.
      # A package edit plus a workflow edit must not become a full sweep.
      selection_args+=(--routed-inputs-only)
    fi
    python3 scripts/ci/select_package_tests.py "${selection_args[@]}" "${PACKAGES[@]}" > "$selected"
  else
    if [ "$full_suite" != "true" ]; then
      echo "::error::Diff unavailable for targeted package tests; refusing a full sweep."
      exit 1
    fi
    echo "Diff unavailable; running every package."
    printf '%s\n' "${PACKAGES[@]}" > "$selected"
  fi
  reuse_package_results
  count="$(wc -l < "$selected" | tr -d ' ')"
  output "selected_packages=$selected"
  output "selected_count=$count"

  needs_ghosttykit=false
  while IFS= read -r pkg; do
    if [ -n "$pkg" ] && references_ghosttykit "$pkg"; then
      needs_ghosttykit=true
    fi
  done < "$selected"
  output "needs_ghosttykit=$needs_ghosttykit"
  write_package_input_keys
  echo "Selected $count of ${#PACKAGES[@]} Swift packages."
}

# The receipt is the {package: key} map reuse_package_results computed (the same
# keys record_passed publishes); when reuse is off it is computed into its own
# file, so record_passed still publishes nothing.
write_package_input_keys() {
  [ -f "${selected:-}" ] || return 0
  local receipt_file="$package_keys" receipt
  [ -f "$receipt_file" ] || receipt_file="$work/package-input-receipt.json"
  if [ ! -f "$receipt_file" ] && ! python3 scripts/ci/package_input_key.py --root . --packages-file "$selected" \
      --extra "xcode=${CMUX_CI_XCODE_APP:-}" --extra "macos=$(sw_vers -productVersion 2>/dev/null || true)" \
      --output "$receipt_file"; then
    rm -f "$receipt_file"
    return 0
  fi
  receipt="$(tr -d "\n" < "$receipt_file")"
  output "package_input_keys=$receipt"
  # Fleet steps do not receive GITHUB_OUTPUT; this marker is copied back by the
  # workflow wrapper alongside the interface-fingerprint receipt.
  printf 'CMUX_PACKAGE_INPUT_KEYS=%s\n' "$receipt"
  PACKAGE_INPUT_KEYS_FILE="$receipt_file"
}

# The workflow's "Select Xcode" step already exported DEVELOPER_DIR through
# GITHUB_ENV. A fleet step selects here, without touching the mini's
# host-global xcode-select default.
select_xcode() {
  if [ -z "${DEVELOPER_DIR:-}" ]; then
    local env_file="$work/xcode.env"
    : > "$env_file"
    GITHUB_ENV="$env_file" CMUX_CI_SKIP_XCODE_SELECT=1 ./scripts/select-ci-xcode.sh
    DEVELOPER_DIR="$(sed -n 's/^DEVELOPER_DIR=//p' "$env_file" | tail -n 1)"
    test -n "$DEVELOPER_DIR"
    export DEVELOPER_DIR
  fi
  pin_sdkroot
}

# SDKROOT is the macOS SDK of the Xcode whose swiftc runs, for every phase.
# Without it an xcrun shim picks its own: on 2026-10-07 the /usr/bin/python3
# shim that starts hung_test_watchdog.py, with DEVELOPER_DIR=Xcode_27.2,
# exported SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk (Swift
# 6.4) to `swift test`, and every suite failed with "Invalid manifest" after a
# good build. An SDKROOT from the environment is replaced: it may be that leak.
pin_sdkroot() {
  local sdk
  sdk="$(env -u SDKROOT DEVELOPER_DIR="$DEVELOPER_DIR" xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
  if [ -z "$sdk" ] || [ ! -d "$sdk" ]; then
    echo "::error title=No macOS SDK::package-test-lane.sh: xcrun found no macOS SDK in $DEVELOPER_DIR (got '$sdk')" >&2
    exit 1
  fi
  SDKROOT="$sdk"
  export SDKROOT
  echo "SDK: $SDKROOT"
}

# A `swift test` whose toolchain and SDK differ compiles no manifest and runs
# no test; say so instead of reporting an ordinary test failure.
toolchain_mismatch() {
  local hit
  hit="$(grep -m1 -oE 'SDK is not supported by the compiler|Invalid manifest|no tests found' "$1" || true)"
  [ -n "$hit" ] || return 1
  echo "::error title=Swift toolchain and SDK differ::$2: swift test reported '$hit' with DEVELOPER_DIR=${DEVELOPER_DIR:-unset} SDKROOT=${SDKROOT:-unset}; no test result here is valid"
}

# A fleet step has no ghostty submodule checkout, only the empty directory git
# leaves for the gitlink. `git -C ghostty` there walks up to the superproject,
# so test for the submodule's own .git instead; the gitlink names the same
# revision a checkout would.
resolve_ghostty_sha() {
  if [ -z "${GHOSTTY_SHA:-}" ] && [ ! -e ghostty/.git ]; then
    GHOSTTY_SHA="$(git rev-parse HEAD:ghostty)"
    export GHOSTTY_SHA
  fi
}

# The workflow restores GhosttyKit.xcframework from the Actions cache first and
# removes an invalid one, so this downloads only on a miss.
ensure_ghosttykit() {
  if [ -f GhosttyKit.xcframework/Info.plist ]; then
    return 0
  fi
  rm -rf GhosttyKit.xcframework
  resolve_ghostty_sha
  if [ -z "${GHOSTTYKIT_ARCHIVE_CACHE_DIR:-}" ] && [ -n "${CI_SHARED_CACHE_DIR:-}" ]; then
    export GHOSTTYKIT_ARCHIVE_CACHE_DIR="$CI_SHARED_CACHE_DIR/ghosttykit-archives"
  fi
  ./scripts/download-prebuilt-ghosttykit.sh
}

# Compile-avoidance shadow (RFC #15391): classify whether the pull request's
# package edits keep every importer-visible interface. Observation only; the
# script never fails and macOS status reads its receipt line.
interface_fingerprint() {
  case "$event" in
    pull_request|merge_group) ;;
    *) return 0 ;;
  esac
  [ -s "$changed" ] || return 0
  echo "::group::Package interface fingerprint"
  python3 scripts/ci/package_interface_fingerprint.py --changed-files "$changed" || true
  echo "::endgroup::"
}

# Sets pkgdir and swift_test_args for one package. The prebuild and the test
# pass share them, so the test pass finds the prebuilt products up to date.
package_args() {
  local pkg="$1"
  pkgdir=""
  if [[ "$pkg" == */* ]]; then
    # A path is accepted only when it is exactly Packages/<group>/<name> with a
    # Package.swift (2026-10-04: a path looked up as a name compiled nothing).
    if [[ "$pkg" =~ ^Packages/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/?$ && "$pkg" != *..* && -f "${pkg%/}/Package.swift" ]]; then
      pkgdir="${pkg%/}"
    fi
  elif [[ "$pkg" =~ ^[A-Za-z0-9_.-]+$ ]]; then
    # Packages live under group folders (Packages/{Shared,iOS,macOS}/);
    # resolve the actual directory so this list stays group-agnostic.
    pkgdir="$(find Packages -mindepth 2 -maxdepth 2 -type d -name "$pkg" -print -quit)"
    [ -z "$pkgdir" ] || [ -f "$pkgdir/Package.swift" ] || pkgdir=""
  fi
  if [ -z "$pkgdir" ]; then
    echo "package '$pkg' not found: give a name under Packages/*/ or a Packages/<group>/<name> path with a Package.swift"
    return 1
  fi
  swift_test_args=(--package-path "$pkgdir" ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"})
  if [ -n "${CMUX_SWIFT_SANITIZE:-}" ]; then
    swift_test_args+=(--sanitize="$CMUX_SWIFT_SANITIZE" --scratch-path "$pkgdir/.build-sanitize-$CMUX_SWIFT_SANITIZE"
      "${sanitize_link_flags[@]}")
  fi
  swiftpm_binary_module_guard "$pkgdir" "$pkgdir/.build${CMUX_SWIFT_SANITIZE:+-sanitize-$CMUX_SWIFT_SANITIZE}"
}

# record_built_ref PKGDIR: after a complete build of PKGDIR, name the commit in
# its .build. A fleet worker keeps a warm .build after a failed or cancelled step
# only when this marker was written for the step's commit during the step (hq
# build-fleet cmd/worker/step_warm.go); a half-written .build is rebuilt cold.
# Sanitizer builds use their own scratch path, which never stays warm.
record_built_ref() {
  [ -z "${CMUX_SWIFT_SANITIZE:-}" ] && [ -d "$1/.build" ] || return 0
  git rev-parse HEAD > "$1/.build/.cmux-ci-built-ref" 2>/dev/null || true
  rm -f "$1/.build/.cmux-ci-unverified"
}

# One package's build. It exits non-zero when the package is not found or its
# build fails, so a compile step run on its own is never green without a
# compile (2026-10-04 false green). prebuild_packages ignores its status: a
# package whose prebuild fails is built again by its `swift test`, which
# reports the error in that package's group as before.
prebuild_one() {
  local pkg="$1" log="$2" started=$SECONDS status=0 args_status=0
  package_args "$pkg" > "$log" 2>&1 || args_status=$?
  if [ "$args_status" -eq 75 ]; then
    # The resolve failed on the network on every try: no build here; the package's run resolves again.
    cat "$log" >&2
    return 75
  elif [ "$args_status" -ne 0 ]; then
    cat "$log" >&2
    echo "error: prebuild of $pkg compiled nothing: package not found." >&2
    return 2
  fi
  python3 scripts/ci/run_with_timeout.py \
    --timeout-seconds "${CMUX_SWIFT_PACKAGE_TEST_TIMEOUT_SECONDS:-900}" \
    -- swift build --build-tests "${swift_test_args[@]}" > "$log" 2>&1 < /dev/null || status=$?
  if [ "$status" -eq 0 ]; then
    record_built_ref "$pkgdir"
    echo "Prebuilt $pkg in $((SECONDS - started))s."
    return 0
  fi
  # The GhosttyKit packages exit 1 on the known cosmetic binaryTarget
  # diagnostic after a complete build; anything else is a failed build.
  if [ "$status" -eq 1 ] && grep -q 'GhosttyKit\.xcframework' "$pkgdir/Package.swift" 2>/dev/null \
    && grep -Fq 'Build complete!' "$log" && grep -Eq 'unexpected binary' "$log"; then
    record_built_ref "$pkgdir"
    echo "Prebuilt $pkg in $((SECONDS - started))s (tolerated the GhosttyKit binaryTarget diagnostic)."
    return 0
  fi
  echo "Prebuild of $pkg exited $status after $((SECONDS - started))s (log: $log)." >&2
  return "$status"
}

# Every package is its own SwiftPM root with its own .build, so each selected
# package compiles its whole dependency closure from scratch, and most of a
# package's lane time is that build. Build and test one after another left the
# runner mostly idle: one package build rarely fills the cores. Build the
# selected packages CMUX_SWIFT_PACKAGE_BUILD_JOBS at a time first; the test
# pass below then finds each build up to date and runs the tests serially as
# before, so no two packages' tests ever overlap.
#
# A fleet step runs with the cores its worker granted it (CMUX_CI_CPU_BUDGET,
# hq build-fleet internal/cpubudget), and every swift build here passes --jobs
# of that grant (swift-test-debug-info.sh). Parallel package builds therefore
# split the grant: at most one build per 2 granted cores, each build getting
# its share as its own CMUX_CI_CPU_BUDGET (3 builds x 2 cores on a 6-core
# grant, where they ran 3 x 6 = 18 compile jobs before). A grant below 4
# leaves one build at a time: the test pass then builds each package in turn.
prebuild_packages() {
  local jobs="${CMUX_SWIFT_PACKAGE_BUILD_JOBS:-3}"
  if ! [[ "$jobs" =~ ^[0-9]+$ ]]; then
    return 0
  fi
  local grant_env=()
  if [[ "${CMUX_CI_CPU_BUDGET:-}" =~ ^[1-9][0-9]*$ ]]; then
    local by_grant=$((CMUX_CI_CPU_BUDGET / 2))
    [ "$by_grant" -ge "$jobs" ] || jobs="$by_grant"
    [ "$jobs" -lt 1 ] || grant_env=(CMUX_CI_CPU_BUDGET="$((CMUX_CI_CPU_BUDGET / jobs))")
  fi
  if [ "$jobs" -le 1 ] || [ "${SELECTED_COUNT:-0}" -le 1 ]; then
    return 0
  fi
  local logs="$work/package-prebuild" started=$SECONDS
  mkdir -p "$logs"
  echo "::group::Prebuild $SELECTED_COUNT Swift packages, $jobs at a time${grant_env[0]:+ (${grant_env[0]} each)}"
  grep -v '^$' "$selected" \
    | env RUNNER_TEMP="$work" ${grant_env[@]+"${grant_env[@]}"} xargs -P "$jobs" -I '{}' \
      bash "$lane_script" prebuild-one '{}' "$logs/{}.log" || true
  echo "::endgroup::"
  echo "Prebuilt $SELECTED_COUNT Swift packages in $((SECONDS - started))s."
}

run_package_tests() {
  # No Xcode scheme executes the SPM package test targets. Run them here
  # so package tests (settings stores, secret-file migration, socket-control
  # convergence, etc.) are a real CI gate, not just compiled.
  # Scoped to packages that build headlessly via SwiftPM (no GhosttyKit /
  # app-target dependency). Add a package here once its `swift test`
  # is confirmed to resolve standalone. A GhosttyKit-referencing
  # package (references_ghosttykit) is the exception: its binaryTarget only needs the
  # xcframework present at the repo root (downloaded earlier in this
  # lane), and their test runners link a C stub for the @_silgen_name
  # symbol instead of the GhosttyKit archive.
  selected="$SELECTED_PACKAGES"
  test -f "$selected"
  echo "Testing $SELECTED_COUNT selected Swift packages."
  # SwiftPM emits an error-severity diagnostic while planning the
  # GhosttyKit binaryTarget (the xcframework's static archive is not
  # lib-prefixed: "unexpected binary name"/"unexpected binary
  # framework"). The build and every test still succeed, but the
  # diagnostic poisons the process exit code on a fresh .build. For
  # the GhosttyKit-referencing packages only, tolerate exactly that
  # case: a nonzero exit passes only when the all-tests-passed summary
  # is present, no test failures are reported, and the only error
  # lines are that known diagnostic. Everything else (compile errors,
  # test failures, crashes) still fails the lane.
  #
  # Every `swift test` below streams live and into "$log" through the
  # hang watchdog. Once the build is done, no test starting or
  # finishing for CMUX_SWIFT_TEST_STALL_SECONDS is a hang: the watchdog
  # names the unfinished tests, samples the xctest and
  # swiftpm-testing-helper stacks into the log, kills the tree and
  # exits 124, which fails the package. The longest single test in
  # these packages takes under a minute. The total limit is a backstop
  # for a run that keeps making slow progress.
  log="$(mktemp -t swift-package-test.XXXXXX)"
  run_swift_test() {
    test_status=0
    python3 scripts/ci/hung_test_watchdog.py \
      --stall-seconds "${CMUX_SWIFT_TEST_STALL_SECONDS:-180}" \
      --timeout-seconds "${CMUX_SWIFT_PACKAGE_TEST_TIMEOUT_SECONDS:-900}" \
      --sample-seconds 5 --label "$pkg" --log "$log" \
      -- swift test "${swift_test_args[@]}" < /dev/null || test_status=$?
    if toolchain_mismatch "$log" "$pkg"; then
      [ "$test_status" -ne 0 ] || test_status=1
    fi
  }
  has_other_error() {
    awk '
      /unexpected binary/ { next }
      /^[[:space:]]*warning:/ { next }
      /:[0-9]+:[0-9]+:[[:space:]]+warning:/ { next }
      /(^|[^a-zA-Z])error:/ { found = 1 }
      END { exit found ? 0 : 1 }
    ' "$log"
  }
  # Every selected package runs even after another one fails, so one broken
  # or hung package cannot hide the results of the packages after it.
  # test_package returns the package's status instead of exiting; every
  # package gets a summary row, and the summary at the end fails the lane.
  if grep -Eqx 'CmuxNext|Packages/macOS/CmuxNext/?' "$selected"; then
    ensure_web_bundles
  fi
  prebuild_packages
  run_default_package_test() {
    # Blacksmith macOS runners intermittently abort a package's
    # test runner at startup (signal 5/6 immediately after "Build
    # complete!", zero test output). That is a runner flake, not a
    # test failure: retry exactly once, and only when no test
    # output was emitted.
    run_swift_test
    if [ "$test_status" -ne 0 ] \
      && grep -Fq 'Build complete!' "$log" \
      && grep -Eq 'Exited with unexpected signal code [56]([^0-9]|$)' "$log" \
      && ! grep -Eq '^(Test Suite|Test Case|◇ |↳ |✔ |✘ )' "$log"; then
      echo "Test runner crashed at startup (runner flake); retrying $pkg once."
      run_swift_test
    fi
    if [ "$test_status" -ne 0 ]; then
      return "$test_status"
    fi
    python3 scripts/ci/require_swift_test_execution.py --log "$log" || return $?
  }
  test_package() {
    local pkg="$1"
    package_args "$pkg" || return $? # 1: not found; 75: the resolve failed on the network (no verdict)
    case "$pkg" in
    # These packages have process-tree suites whose child fixtures
    # share global process resources (CmuxPushRegistration: its URLProtocol
    # stubs, as when it was part of CmuxAuthRuntime); run each suite in its
    # own Swift Testing process.
    CmuxAuthRuntime|CmuxPushRegistration)
      ./scripts/ci/run-swift-testing-suites.sh "$pkgdir" || return $?
      ;;
    *)
      if ! references_ghosttykit "$pkg"; then
        run_default_package_test
        return $?
      fi
      run_swift_test
      if [ "$test_status" -ne 0 ]; then
        if [ "$test_status" -eq 1 ] \
          && grep -Eq 'error:.*unexpected binary' "$log" \
          && python3 scripts/ci/require_swift_test_execution.py --log "$log" \
          && ! grep -Eq 'with [1-9][0-9]* failures?' "$log" \
          && ! grep -Fq 'Exited with unexpected signal code' "$log" \
          && ! has_other_error; then
          echo "Tolerated cosmetic GhosttyKit binaryTarget diagnostic; all tests passed."
        else
          return "$test_status"
        fi
      else
        python3 scripts/ci/require_swift_test_execution.py --log "$log" || return $?
      fi
      ;;
    esac
  }

  summary=()
  passed=()
  if [ -f "$reused_packages" ]; then
    while IFS= read -r pkg; do
      [ -n "$pkg" ] && passed+=("$pkg")
    done < "$reused_packages"
  fi
  failed=0
  first_failure_status=0
  no_verdict=0
  while IFS= read -r pkg; do
    [ -n "$pkg" ] || continue
    echo "::group::swift test $pkg"
    started=$SECONDS
    package_status=0
    test_package "$pkg" < /dev/null || package_status=$?
    echo "::endgroup::"
    seconds=$((SECONDS - started))
    if [ "$package_status" -eq 0 ]; then
      result=passed
      passed+=("$pkg")
    elif [ "$package_status" -eq 75 ]; then
      # Its resolve failed on the network on every try: no test of it ran. Not a failure; the lane goes on,
      # and it ends with 75 (no verdict) only when no package failed for real.
      no_verdict=$((no_verdict + 1))
      result="no verdict (fetch)"
      echo "::warning title=Swift package not tested::$pkg: fetch failed, no test ran (network, after retries); rerun the step"
    else
      failed=$((failed + 1))
      [ "$first_failure_status" -ne 0 ] || first_failure_status="$package_status"
      if [ "$package_status" -eq 124 ]; then
        # The watchdog already annotated the stall with the tests it
        # stopped; one annotation per package is enough.
        result=stalled
      else
        result="failed (exit $package_status)"
        echo "::error title=Swift package tests failed::$pkg failed with exit status $package_status after ${seconds}s"
      fi
    fi
    summary+=("$(printf '%-34s %-18s %6ss' "$pkg" "$result" "$seconds")")
  done < "$selected"

  table="$(
    printf '%-34s %-18s %7s\n' package result time
    printf '%s\n' ${summary[@]+"${summary[@]}"}
  )"
  printf 'Swift package test results:\n%s\n' "$table"
  record_passed ${passed[@]+"${passed[@]}"}
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '### Swift package tests\n\n```\n%s\n```\n' "$table" >> "$GITHUB_STEP_SUMMARY"
  fi
  if [ "$failed" -ne 0 ]; then
    echo "$failed of ${#summary[@]} Swift packages failed."
    exit "$first_failure_status"
  fi
  if [ "$no_verdict" -ne 0 ]; then
    echo "$no_verdict of ${#summary[@]} Swift packages were not tested: fetch failed, no test ran (exit 75, no verdict)."
    exit 75
  fi
}

# The cmux-next package tests read the web bundles, which are build output since cx-vn5:
# make them current before a CmuxNext build (scripts/ci/ensure-web-bundles.sh).
ensure_web_bundles() {
  echo "::group::cmux-next web bundles"
  bash scripts/ci/ensure-web-bundles.sh
  echo "::endgroup::"
}

# The live-daemon suites (FirstLaunchTests, ClassicImportTests,
# ClassicMigrationTests, ...) start this tree's hosted cmux-tui; without it
# they skip. Fetch it once, as run-swift-testing-suites.sh does: this head's
# tree, else the newest published tree when the head changes no cmux-tui input.
# Never waits for an unpublished tree, and a failed fetch only means those
# suites skip. CMUX_NEXT_TUI_TREE_PATH names the binary for the tests.
ensure_cmux_tui_tree() {
  [ -z "${CMUX_NEXT_TUI_TREE_PATH:-}" ] || return 0
  local pin=scripts/cmux-next/pin-cmux-tui.sh tree_path key
  [ -f "$pin" ] || return 0
  echo "::group::cmux-tui for the live-daemon suites"
  export CMUX_TUI_TREE_WAIT_SECONDS="${CMUX_TUI_TREE_WAIT_SECONDS:-0}"
  if tree_path="$(bash "$pin" path 2>/dev/null)" && [ -n "$tree_path" ]; then
    if [ ! -x "$tree_path" ] && ! bash "$pin" fetch >&2; then
      tree_path=""
      if key="$(bash "$pin" fallback-key 2>/dev/null)" && [ -n "$key" ] && CMUX_TUI_TREE_KEY="$key" bash "$pin" fetch >&2; then
        tree_path="$(CMUX_TUI_TREE_KEY="$key" bash "$pin" path 2>/dev/null)" || tree_path=""
        echo "This head's cmux-tui tree is not published; the live-daemon suites use the newest published tree $key."
      else
        echo "pin-cmux-tui.sh fetch failed; the live-daemon suites will skip."
      fi
    fi
    [ -z "$tree_path" ] || [ ! -x "$tree_path" ] || export CMUX_NEXT_TUI_TREE_PATH="$tree_path"
  fi
  echo "::endgroup::"
}

# On Linux a suite runs only for a package scripts/ci/swift-linux-packages.txt lists, with that row's
# ENV and only filters that name one of its test targets; it selects no Xcode and no macOS SDK.
# CMUX_PACKAGE_LANE_TEST_OS stands in for `uname -s` in the lane's tests (Linux or Darwin, on any host).
linux_list=scripts/ci/swift-linux-packages.txt
lane_os="${CMUX_PACKAGE_LANE_TEST_OS:-$(uname -s)}"
linux_suite_setup() {
  local dir targets envs row="" filter target ok pair
  if [ -f "$linux_list" ]; then
    row="$(awk -v p="$suite_package" '$1 == p { print; exit }' "$linux_list")"
  fi
  if [ -z "$row" ]; then
    echo "::error title=Not a Linux package::package-test-lane.sh: $suite_package is not in $linux_list; its suites run on macOS" >&2
    exit 2
  fi
  read -r dir targets envs < <(printf '%s\n' "$row")
  for filter in "${suite_filters[@]}"; do
    ok=0
    IFS=, read -r -a linux_targets < <(printf '%s\n' "$targets")
    for target in "${linux_targets[@]}"; do
      case "$filter" in "$target"|"$target".*|"$target"/*) ok=1 ;; esac
    done
    if [ "$ok" -ne 1 ]; then
      echo "::error title=Not a Linux test target::package-test-lane.sh: filter '$filter' names none of $suite_package's Linux test targets ($targets); it runs on macOS" >&2
      exit 2
    fi
  done
  if [ "${envs:--}" != - ]; then
    IFS=, read -r -a linux_envs < <(printf '%s\n' "$envs")
    for pair in "${linux_envs[@]}"; do
      [[ "$pair" =~ ^[A-Z_][A-Z0-9_]*=[A-Za-z0-9_.:/-]*$ ]] || { echo "package-test-lane.sh: bad ENV '$pair' in $linux_list" >&2; exit 2; }
      export "${pair?}"
    done
  fi
  echo "Linux: $(swift --version 2>/dev/null | head -n 1) (${envs:--})"
}

# expand_each_filters PACKAGE: replaces each `each:WORD` in suite_filters with one ^Target\.Suite/ filter per suite
# of the built PACKAGE whose name holds WORD (require_swift_test_execution.py --list-filters, the suite runner's
# list), so each runs in its own process through the loop below with every check a named suite gets. One process
# for a broad filter shares one main thread: `--filter Sidebar` started about 250 GUI tests at once and none
# finished for minutes until the watchdog ended it (fleet bd721902, 2026-11-15). A word that names no suite fails.
expand_each_filters() {
  local package="$1" filter word list filters expanded=() found=() matched line suite
  local discovery_status=0 discovery_log
  list="$(mktemp -t swift-suite-list.XXXXXX)" filters="$(mktemp -t swift-suite-filters.XXXXXX)"
  discovery_log="$(mktemp -t swift-suite-discovery.XXXXXX)"
  if [ "${targeted_build:-0}" = 1 ]; then
    SWIFT_BACKTRACE=enable=no python3 scripts/ci/run_with_timeout.py --timeout-seconds "${CMUX_SWIFT_TEST_SUITE_TIMEOUT_SECONDS:-300}" \
      -- python3 scripts/ci/run_swift_test_bundle.py --list "${targeted_bundle_args[@]}" \
        --xctest-helper "$targeted_xctest_helper" --helper "$targeted_testing_helper" \
        --platform "$targeted_platform_path" --sdk "$targeted_sdk_path" \
        --out "$targeted_all_tests" --xctest-out "$targeted_xctest_tests" \
      < /dev/null > /dev/null 2> "$discovery_log" || discovery_status=$?
    [ ! -f "$targeted_all_tests" ] || cp "$targeted_all_tests" "$list"
  elif [ "${linux_direct_xctest:-0}" = 1 ]; then
    SWIFT_BACKTRACE=enable=no python3 scripts/ci/run_with_timeout.py --timeout-seconds "${CMUX_SWIFT_TEST_SUITE_TIMEOUT_SECONDS:-300}" \
      -- python3 scripts/ci/run_swift_test_bundle.py --list --linux-binary "$linux_xctest_bin" \
        --out "$targeted_all_tests" --xctest-out "$targeted_xctest_tests" \
      < /dev/null > /dev/null 2> "$discovery_log" || discovery_status=$?
    [ ! -f "$targeted_all_tests" ] || cp "$targeted_all_tests" "$list"
  else
    SWIFT_BACKTRACE=enable=no python3 scripts/ci/run_with_timeout.py --timeout-seconds "${CMUX_SWIFT_TEST_SUITE_TIMEOUT_SECONDS:-300}" \
      -- swift test list ${configuration[@]+"${configuration[@]}"} --package-path "$package" --skip-build \
      < /dev/null > "$list" 2> "$discovery_log" || discovery_status=$?
  fi
  # A toolchain/SDK mismatch first shows in discovery, whatever its exit: name it, as the test step does, before
  # its lines read as "unrecognized Swift test discovery record" (base run 46008833629).
  if cat "$list" >> "$discovery_log" && toolchain_mismatch "$discovery_log" "$package (swift test list)"; then
    cat "$discovery_log" >&2
    [ "$discovery_status" -ne 0 ] || discovery_status=1
    record_suite_outcome discovery "$discovery_status" "$discovery_log"
    exit "$discovery_status"
  fi
  if [ "$discovery_status" -ne 0 ]; then
    cat "$discovery_log" >&2
    exit "$discovery_status"
  fi
  local has_each=0
  for filter in "${suite_filters[@]}"; do
    [[ "$filter" != each:* ]] || { has_each=1; break; }
  done
  if [ "$has_each" -eq 1 ]; then
    python3 scripts/ci/require_swift_test_execution.py --list-filters "$list" > "$filters" 2> "$discovery_log" || discovery_status=$?
    if [ "$discovery_status" -ne 0 ]; then
      cat "$discovery_log" >&2
      record_suite_outcome discovery "$discovery_status" "$discovery_log"
      exit "$discovery_status"
    fi
    for filter in "${suite_filters[@]}"; do
      [[ "$filter" == each:* ]] || { expanded+=("$filter"); continue; }
      if [ "$lane_os" = Linux ]; then
        echo "package-test-lane.sh: $filter runs on macOS only" >&2; exit 2
      fi
      word="${filter#each:}"
      matched=0
      while IFS= read -r line; do
        suite="$(filter_label "$line")"
        suite="${suite#*.}"
        if [[ "$suite" == *"$word"* ]]; then
          expanded+=("$line") found+=("$line")
          matched=$((matched + 1))
        fi
      done < "$filters"
      if [ "$matched" -eq 0 ]; then
        echo "::error title=Swift suite no result::$filter in $package: no suite name holds $word" >&2; exit 2
      fi
      echo "$filter: $matched suites, each in its own process"
    done
    suite_filters=("${expanded[@]}")
  fi
  local requested=()
  for filter in "${suite_filters[@]}"; do
    requested+=("--require-filter=$(swift_filter "$filter")")
  done
  python3 scripts/ci/require_swift_test_execution.py --list-filters "$list" "${requested[@]}" > /dev/null 2> "$discovery_log" || discovery_status=$?
  if [ "$discovery_status" -ne 0 ]; then
    cat "$discovery_log" >&2
    record_suite_outcome discovery "$discovery_status" "$discovery_log"
    exit "$discovery_status"
  fi
  # The suites each: found, one per line: one whose own traits skip all of it (an opt-in gallery or profile,
  # a display check) is "skipped", not "no result", since nobody named it; a named suite that runs nothing fails.
  printf '%s\n' ${found[@]+"${found[@]}"} > "$each_found"
}

# filter_label FILTER: Target.Suite for an expanded ^Target\.Suite/ filter, else FILTER as given.
filter_label() {
  local label="${1#^}"
  label="${label%/}"
  printf '%s' "${label//\\/}"
}

# swift_filter FILTER: the --filter regex for FILTER. swift test matches it unanchored, so on Linux,
# where only the listed targets may run, it is anchored with its dots escaped and must end at a
# target, suite or test boundary: ListedTests never reaches ListedTestsExtra. The suite parser
# accepts only [A-Za-z0-9_./:-] in a filter, so '.' is its one regex metacharacter (no |, *, [, (,
# ^, $, +, ?, \). macOS passes FILTER as is.
swift_filter() {
  if [ "$lane_os" = Linux ]; then
    printf '^%s($|[./(])' "${1//./\\.}"
  else
    printf '%s' "$1"
  fi
}

# require_display_screen: a display step (cmux-ci run --display marks it CMUX_CI_DISPLAY_ROUTED=1) is on-screen
# evidence only when its session has a screen, so it asserts one before it builds and fails without one: it never
# reads as a pass with its screen tests skipped. 2026-10-31: P0 display run 20b78078 reached aws-m4pro-2 with no
# console session; TitlebarDoubleClickTests skipped on `NSScreen.main == nil` and the step exited 0. The check is
# AppKit's own screen list read by osascript (JavaScript for Automation) in this step's session, the session the
# test process inherits; at most 30 s.
require_display_screen() {
  [ "${CMUX_CI_DISPLAY_ROUTED:-}" = 1 ] && [ "$lane_os" != Linux ] || return 0
  local out err rc=0
  # stdout only is the answer: AppKit may log a harmless line on stderr in a real Aqua session.
  err="$(mktemp -t display-screen.XXXXXX)"
  out="$(perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 30 osascript -l JavaScript \
    -e 'ObjC.import("AppKit"); $.NSScreen.screens.count' < /dev/null 2>"$err")" || rc=$?
  out="${out//[[:space:]]/}"
  if [ "$rc" -eq 0 ] && [[ "$out" =~ ^[1-9][0-9]*$ ]]; then
    echo "display step: this session has $out screen(s)"
    rm -f "$err"
    return 0
  fi
  echo "::error title=Display step has no screen::this display step's session has no screen (NSScreen.screens: ${out:-none}, exit $rc: $(head -c 300 "$err" | tr '\n' ' ')); its screen tests would skip, so it is no on-screen evidence. A display step must run in a console (Aqua) session: cmux-ci run --display sends it to a gui-session-v1 worker."
  rm -f "$err"
  exit 1
}

# CmuxMobileKit's binary target, Frameworks/CmuxMobileLinkFFI.xcframework, is gitignored and built from
# cmux-next-ios/rust; SwiftPM loads no part of the package without it (macOS links none of it: its
# dependents name it for iOS only). The worker's source-keyed cache (scripts/ci/ios_ffi_cache.py, the
# simulator steps fill it) gives it in seconds; a miss builds it, as cmux-next-ios-kit.yml does.
ensure_mobile_link_ffi() {
  local xcf=cmux-next-ios/CmuxMobileKit/Frameworks/CmuxMobileLinkFFI.xcframework
  local work key rc=0 ffi_probe="" ffi_rc=0 probe_rc=0
  [ ! -f "$xcf/Info.plist" ] || { echo "CmuxMobileLinkFFI.xcframework: present"; return 0; }
  export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.cargo/bin"
  work="$(mktemp -d "${TMPDIR:-/tmp}/kit-ffi.XXXXXX")"
  key="$(python3 -I scripts/ci/ios_ffi_cache.py key "$PWD" "$work/inputs.json" 2>"$work/key.log")" || rc=$?
  if [ "$rc" -eq 0 ] && [[ "$key" =~ ^[0-9a-f]{64}$ ]] \
    && python3 -I scripts/ci/ios_ffi_cache.py restore "$PWD" "$key" "$work/inputs.json" >"$work/restore.log" 2>&1 && [ -f "$xcf/Info.plist" ]; then
    echo "CmuxMobileLinkFFI.xcframework: cache hit ${key:0:12}"
    rm -rf "$work"
    return 0
  fi
  echo "::group::CmuxMobileLinkFFI.xcframework build (no cache entry)"
  if [ "$rc" -eq 0 ] && [[ "$key" =~ ^[0-9a-f]{64}$ ]]; then
    python3 -I scripts/ci/ios_ffi_cache.py probe "$work/inputs.json" "$work/tip.json" >>"$work/ffi-cache.log" 2>&1 &
    ffi_probe=$!
  fi
  rm -f "$work/ffi-build.rc"
  ffi_rc=0
  JOBS="${JOBS:-8}" python3 -I scripts/ci/ios_ffi_cache.py build "$PWD" "$work/ffi-build.rc" bash cmux-next-ios/rust/scripts/build-xcframework.sh || ffi_rc=$?
  if [ -f "$work/ffi-build.rc" ]; then
    ffi_rc="$(cat "$work/ffi-build.rc")"
  else
    ffi_rc=0
    JOBS="${JOBS:-8}" bash cmux-next-ios/rust/scripts/build-xcframework.sh || ffi_rc=$?
  fi
  if [ "$ffi_rc" -ne 0 ]; then
    if [ -n "$ffi_probe" ]; then
      kill "$ffi_probe" 2>/dev/null || true
      wait "$ffi_probe" 2>/dev/null || true
    fi
    rm -rf "$work"
    echo "::endgroup::"
    echo "::error title=CmuxMobileLinkFFI build failed::package-test-lane.sh: build-xcframework.sh failed; no kit test ran" >&2
    exit 1
  fi
  if [ -n "$ffi_probe" ]; then
    probe_rc=0
    wait "$ffi_probe" || probe_rc=$?
    [ "$probe_rc" -eq 0 ] || rm -f "$work/tip.json"
    python3 -I scripts/ci/ios_ffi_cache.py store "$PWD" "$work/inputs.json" "$work/tip.json" >>"$work/ffi-cache.log" 2>&1 || true
  fi
  rm -rf "$work"
  echo "::endgroup::"
}

record_suite_outcome() {
  local phase="$1" status="$2" log="${3:-}" arguments=()
  [ -n "${suite_outcome_state:-}" ] || return 0
  [ -z "$log" ] || arguments+=(--log "$log")
  python3 scripts/ci/package-test-lane/swift_suite_outcomes.py record --state "$suite_outcome_state" \
    --phase "$phase" --status "$status" ${arguments[@]+"${arguments[@]}"} || true
}

run_suite() {
  local app_ffi_link=()
  if [ "$lane_os" = Linux ]; then
    linux_suite_setup
    # CmuxNext's Linux shape links CCmuxAppFFI as libcmux_app_ffi.a built here (scripts/ci/app_ffi_linux.py).
    if [ "$suite_package" = Packages/macOS/CmuxNext ]; then
      local app_ffi_lib
      echo "::group::libcmux_app_ffi.a for Linux"
      if ! app_ffi_lib="$(python3 scripts/ci/app_ffi_linux.py build)"; then
        echo "::endgroup::"
        echo "::error title=CCmuxAppFFI build failed::package-test-lane.sh: scripts/ci/app_ffi_linux.py build failed; no CmuxNext test ran" >&2
        exit 1
      fi
      echo "::endgroup::"
      app_ffi_link=(-Xlinker -L -Xlinker "$app_ffi_lib")
    fi
  else
    select_xcode
    echo "Xcode: $DEVELOPER_DIR"
  fi
  require_display_screen
  if grep -q 'GhosttyKit\.xcframework' "$suite_package/Package.swift"; then
    ensure_ghosttykit
  fi
  if [ "$suite_package" = cmux-next-ios/CmuxMobileKit ] && [ "$lane_os" != Linux ]; then
    ensure_mobile_link_ffi
  fi
  # CMUX_SWIFT_SUITE_CONFIGURATION=release builds the suites optimized (measurements of what the
  # user runs); @testable imports then need -enable-testing. The default stays debug.
  local configuration=(-c "${CMUX_SWIFT_SUITE_CONFIGURATION:-debug}" ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"}
    ${app_ffi_link[@]+"${app_ffi_link[@]}"})
  # Release keeps DEBUG defined, so test helpers behind #if DEBUG still build; the code is optimized.
  # The Xcode 26.6 optimizer crashes in CopyPropagation on CmuxNextSettingsTests (signal 6), so a
  # release suite build turns that one SIL pass off.
  if [ "${CMUX_SWIFT_SUITE_CONFIGURATION:-debug}" = release ]; then
    configuration+=(-Xswiftc -enable-testing -Xswiftc -DDEBUG -Xswiftc -Xllvm -Xswiftc -sil-disable-pass=copy-propagation)
  fi
  # CMUX_SWIFT_SANITIZE (crash program phase 3): the suites build and run under the sanitizer in
  # its own scratch folder; the group line names it, so a sanitizer step's log shows it ran.
  if [ -n "${CMUX_SWIFT_SANITIZE:-}" ]; then
    configuration+=(--sanitize="$CMUX_SWIFT_SANITIZE" --scratch-path "$suite_package/.build-sanitize-$CMUX_SWIFT_SANITIZE"
      "${sanitize_link_flags[@]}")
  fi
  # A filter that names no test this configuration compiles (a helper type named *Tests, a suite inside an #if
  # the build leaves out) fails the step at discovery, after the build: refuse it now, in seconds, from the
  # source (scripts/ci/swift_static_suites.py; 2026-12-03 an omnibar gate lost two 13-minute CmuxNext builds
  # per shard this way). The build-time guard below still reads what the build really holds.
  # CMUX_SWIFT_STATIC_SUITE_CHECK=0 skips it should the reader ever be wrong.
  local absent_rows=()
  if [ "$lane_os" != Linux ] && [ "${CMUX_SWIFT_STATIC_SUITE_CHECK:-1}" != 0 ]; then
    local static_configuration=debug
    [ "${CMUX_SWIFT_SUITE_CONFIGURATION:-debug}" != release ] || static_configuration=release
    # SWIFT_SUITES_ONLY=1: a change picked these suites, not a person (swift-test-fleet-wait.sh). Its route reads the
    # pull request merged with its base, so a suite only the base has can be among them. It did not run here; that is no
    # reason to run none of the others.
    if [ "${SWIFT_SUITES_ONLY:-}" = 1 ]; then
      local sorted_suites sorted_as sorted_name kept_suites=()
      sorted_suites="$(python3 scripts/ci/swift_static_suites.py check "$suite_package" "${suite_filters[@]}" \
        --configuration "$static_configuration" --sort)" || exit 1
      while read -r sorted_as sorted_name; do
        case "$sorted_as" in
          kept) kept_suites+=("$sorted_name") ;;
          gone) absent_rows+=("$(printf '%-48s %-24s %6ss' "$sorted_name" "skipped (not in this commit)" 0)") ;;
        esac
      done < <(printf '%s\n' "$sorted_suites")
      if [ "${#kept_suites[@]}" -eq 0 ]; then
        printf 'Swift suite results (%s):\n' "$suite_package"
        printf '%-48s %-24s %7s\n' suite result time
        printf '%s\n' "${absent_rows[@]}"
        echo "0 of ${#absent_rows[@]} suites ran: this commit has none of them (exit 77)"
        exit 77
      fi
      suite_filters=("${kept_suites[@]}")
    else
      python3 scripts/ci/swift_static_suites.py check "$suite_package" "${suite_filters[@]}" \
        --configuration "$static_configuration" || exit 1
    fi
  fi
  local suite_outcome_state outcome_status=0 outcome_filter outcome_configuration outcome_args=()
  suite_outcome_state="$(mktemp -t swift-suite-outcome.XXXXXX)"
  for outcome_filter in "${suite_filters[@]}"; do
    outcome_args+=("--filter=$outcome_filter")
  done
  for outcome_configuration in "${configuration[@]}"; do
    outcome_args+=("--configuration=$outcome_configuration")
  done
  python3 scripts/ci/run_with_timeout.py --timeout-seconds 15 -- python3 scripts/ci/package-test-lane/swift_suite_outcomes.py check --state "$suite_outcome_state" --package "$suite_package" \
    --lane-script "$lane_script" "${outcome_args[@]}" || outcome_status=$?
  if { [ "$outcome_status" -eq 1 ] || [ "$outcome_status" -eq 2 ]; } && [ -s "${CMUX_CI_SUITE_FAILURE_FILE:-/dev/null}" ]; then
    exit "$outcome_status"
  fi
  local suite_prism_state="" suite_prism_hits="" prism_hit_count=0 prism_hit_rows=() prism_passed_filters=()
  if [ -f scripts/ci/reuse_package_results.py ] && [ "${#suite_filters[@]}" -gt 0 ]; then
    suite_prism_state="$(mktemp -t swift-suite-prism-state.XXXXXX)"
    suite_prism_hits="$(mktemp -t swift-suite-prism-hits.XXXXXX)"
    local prism_filter_args=() pf
    for pf in "${suite_filters[@]}"; do
      prism_filter_args+=(--filter "$pf")
    done
    python3 scripts/ci/run_with_timeout.py --timeout-seconds 15 -- \
      python3 -I scripts/ci/reuse_package_results.py --suite-check \
      --repo . --package "$suite_package" \
      --state "$suite_prism_state" --hits-out "$suite_prism_hits" \
      --suite-config "${CMUX_SWIFT_SUITE_CONFIGURATION:-debug}" \
      --suite-debug-info "${CMUX_SWIFT_TEST_DEBUG_INFO:-}" \
      --suite-index-store "${CMUX_SWIFT_TEST_INDEX_STORE:-}" \
      --suite-sanitize "${CMUX_SWIFT_SANITIZE:-}" \
      --overlay-scope package-test-lane \
      "${prism_filter_args[@]}" || : > "$suite_prism_hits"
    if [ -s "$suite_prism_hits" ]; then
      local prism_remaining=()
      for pf in "${suite_filters[@]}"; do
        if grep -qxF -- "$pf" "$suite_prism_hits"; then
          prism_hit_count=$((prism_hit_count + 1))
          prism_hit_rows+=("$(printf '%-48s %-24s %6ss' "$(filter_label "$pf")" "passed (prismd)" 0)")
        else
          prism_remaining+=("$pf")
        fi
      done
      if [ "${#prism_remaining[@]}" -eq 0 ] && [ "$prism_hit_count" -gt 0 ]; then
        local cached_rows=("${prism_hit_rows[@]}" ${absent_rows[@]+"${absent_rows[@]}"})
        local cached_table
        cached_table="$(printf '%-48s %-24s %7s\n' suite result time; printf '%s\n' "${cached_rows[@]}")"
        printf 'Swift suite results (%s):\n%s\n' "$suite_package" "$cached_table"
        if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
          printf '### Swift suites (%s)\n\n```\n%s\n```\n' "$suite_package" "$cached_table" >> "$GITHUB_STEP_SUMMARY"
        fi
        echo "All $prism_hit_count suites passed ($prism_hit_count cached via prismd)."
        record_suite_outcome passed 0
        rm -f "$suite_prism_state" "$suite_prism_hits"
        return 0
      fi
      if [ "$prism_hit_count" -gt 0 ]; then
        suite_filters=("${prism_remaining[@]}")
      fi
    fi
  fi
  # On Linux, CmuxNext builds only its Linux shape (CMUX_SWIFTPM_TARGET_LINUX: targets that read
  # neither the web bundles nor cmux-tui's daemon), and the swift container has no curl to fetch bun.
  # Overlap ensure_web_bundles (needed before swift build) with fleet-test-products / swiftpm prefetch,
  # and overlap ensure_cmux_tui_tree (needed only at test runtime) with both prefetch and swift build.
  local web_bundles_pid="" web_bundles_log=""
  local cmux_tui_pid="" cmux_tui_log="" cmux_tui_path_file=""
  local targeted_targets_pid="" targeted_targets_file=""
  cleanup_suite_setup_bg() {
    if [ -n "$web_bundles_pid" ]; then
      kill "$web_bundles_pid" 2>/dev/null || true
      wait "$web_bundles_pid" 2>/dev/null || true
      web_bundles_pid=""
    fi
    if [ -n "$cmux_tui_pid" ]; then
      kill "$cmux_tui_pid" 2>/dev/null || true
      wait "$cmux_tui_pid" 2>/dev/null || true
      cmux_tui_pid=""
    fi
    if [ -n "$targeted_targets_pid" ]; then
      kill "$targeted_targets_pid" 2>/dev/null || true
      wait "$targeted_targets_pid" 2>/dev/null || true
      targeted_targets_pid=""
    fi
    if [ -n "${catalogs_pid:-}" ]; then
      kill "$catalogs_pid" 2>/dev/null || true
      wait "$catalogs_pid" 2>/dev/null || true
      catalogs_pid=""
    fi
    rm -f ${web_bundles_log:+"$web_bundles_log"} ${cmux_tui_log:+"$cmux_tui_log"} ${cmux_tui_path_file:+"$cmux_tui_path_file"} ${targeted_targets_file:+"$targeted_targets_file"} ${catalogs_log:+"$catalogs_log"}
  }
  join_web_bundles_bg() {
    [ -n "$web_bundles_pid" ] || return 0
    local rc=0
    wait "$web_bundles_pid" || rc=$?
    web_bundles_pid=""
    [ ! -s "$web_bundles_log" ] || cat "$web_bundles_log"
    rm -f "$web_bundles_log"
    web_bundles_log=""
    return "$rc"
  }
  join_cmux_tui_bg() {
    [ -n "$cmux_tui_pid" ] || return 0
    local rc=0 resolved_tui=""
    wait "$cmux_tui_pid" || rc=$?
    cmux_tui_pid=""
    [ ! -s "$cmux_tui_log" ] || cat "$cmux_tui_log"
    if [ "$rc" -eq 0 ] && [ -s "$cmux_tui_path_file" ]; then
      resolved_tui="$(head -n 1 "$cmux_tui_path_file")"
      [ -z "$resolved_tui" ] || [ ! -x "$resolved_tui" ] || export CMUX_NEXT_TUI_TREE_PATH="$resolved_tui"
    fi
    rm -f "$cmux_tui_log" "$cmux_tui_path_file"
    cmux_tui_log=""
    cmux_tui_path_file=""
    return "$rc"
  }
  if [ "$lane_os" != Linux ]; then
    if [ "${CMUX_PACKAGE_LANE_OVERLAP_SETUP:-1}" != 0 ]; then
      case "$suite_package" in
        Packages/macOS/CmuxNext|Packages/macOS/CmuxNativeSidebarGallery)
          web_bundles_log="$(mktemp -t swift-web-bundles.XXXXXX)"
          ( ensure_web_bundles ) >"$web_bundles_log" 2>&1 &
          web_bundles_pid=$!
          ;;
      esac
      if [ "$suite_package" = Packages/macOS/CmuxNext ] && [ -z "${CMUX_NEXT_TUI_TREE_PATH:-}" ]; then
        cmux_tui_log="$(mktemp -t swift-cmux-tui.XXXXXX)"
        cmux_tui_path_file="$(mktemp -t swift-cmux-tui-path.XXXXXX)"
        (
          tui_needed=1
          if [ "${CMUX_PACKAGE_LANE_SKIP_UNUSED_TUI:-1}" != 0 ]; then
            tui_verdict="$(python3 scripts/ci/swift_static_suites.py needs-tui "$suite_package" "${suite_filters[@]}" 2>/dev/null || true)"
            [ "$tui_verdict" != "no-tui" ] || tui_needed=0
          fi
          if [ "$tui_needed" = 1 ]; then
            ensure_cmux_tui_tree
            [ -z "${CMUX_NEXT_TUI_TREE_PATH:-}" ] || printf '%s\n' "$CMUX_NEXT_TUI_TREE_PATH" > "$cmux_tui_path_file"
          fi
        ) >"$cmux_tui_log" 2>&1 &
        cmux_tui_pid=$!
      fi
    else
      case "$suite_package" in
        Packages/macOS/CmuxNext|Packages/macOS/CmuxNativeSidebarGallery)
          ensure_web_bundles ;;
      esac
      if [ "$suite_package" = Packages/macOS/CmuxNext ] && [ -z "${CMUX_NEXT_TUI_TREE_PATH:-}" ]; then
        local tui_needed=1 tui_verdict=""
        if [ "${CMUX_PACKAGE_LANE_SKIP_UNUSED_TUI:-1}" != 0 ]; then
          tui_verdict="$(python3 scripts/ci/swift_static_suites.py needs-tui "$suite_package" "${suite_filters[@]}" 2>/dev/null || true)"
          [ "$tui_verdict" != "no-tui" ] || tui_needed=0
        fi
        [ "$tui_needed" != 1 ] || ensure_cmux_tui_tree
      fi
    fi
  fi
  local scratch="$suite_package/.build${CMUX_SWIFT_SANITIZE:+-sanitize-$CMUX_SWIFT_SANITIZE}"
  # CMUX_SWIFT_TEST_PRODUCTS=fleet: run on the test bundles a fleet job built for this commit
  # (scripts/ci/fleet-test-products.py) instead of building them here. Debug, unsanitized suites of a
  # whole package only. When the fleet has no products (no verdict, a red build, an unreachable
  # controller), this Mac builds them as it always has, and the log says so.
  local fleet_products=0
  if [ "${CMUX_SWIFT_TEST_PRODUCTS:-build}" = fleet ] && [ "$lane_os" != Linux ] \
    && [ "${CMUX_SWIFT_SUITE_CONFIGURATION:-debug}" = debug ] && [ -z "${CMUX_SWIFT_SANITIZE:-}" ] \
    && [ -z "${CMUX_SWIFT_TEST_DEBUG_INFO:-}" ]; then
    echo "::group::fleet test products $suite_package"
    local products_started=$SECONDS
    if python3 scripts/ci/fleet-test-products.py "$suite_package"; then
      fleet_products=1
      echo "fleet test products: in place after $((SECONDS - products_started))s; this Mac builds nothing"
    else
      echo "::warning title=Fleet test products::$suite_package: no fleet test products for this commit; building them on this Mac"
    fi
    echo "::endgroup::"
  fi
  local targeted_build=0 targeted_targets=() targeted_bin_path="" targeted_bundle_args=()
  local targeted_xctest_tool="" targeted_xctest_helper="" targeted_testing_helper=""
  local targeted_platform_path="" targeted_sdk_path="" targeted_all_tests="" targeted_xctest_tests=""
  if [ "$fleet_products" != 1 ]; then
  local suite_swift_ver_b64="${CMUX_SWIFTPM__SWIFT_VERSION_B64:-}"
  if [ -z "$suite_swift_ver_b64" ] && declare -F swiftpm_capture_swift_version_b64 >/dev/null 2>&1; then
    suite_swift_ver_b64="$(swiftpm_capture_swift_version_b64)"
  fi
  # Overlap static target discovery (reads Package.swift + Tests/ only, never .build/)
  # with swiftpm_binary_module_guard and ensure_web_bundles.
  if [ "$lane_os" != Linux ] && [ -z "${CMUX_SWIFT_SANITIZE:-}" ] && [ "${CMUX_SWIFT_SUITE_TARGETED_BUILD:-1}" != 0 ]; then
    local static_target_configuration=debug
    [ "${CMUX_SWIFT_SUITE_CONFIGURATION:-debug}" != release ] || static_target_configuration=release
    targeted_targets_file="$(mktemp -t swift-suite-targets.XXXXXX)"
    python3 scripts/ci/swift_static_suites.py targets "$suite_package" "${suite_filters[@]}" \
      --configuration "$static_target_configuration" > "$targeted_targets_file" 2>/dev/null < /dev/null &
    targeted_targets_pid=$!
  fi
  CMUX_SWIFTPM__SWIFT_VERSION_B64="$suite_swift_ver_b64" swiftpm_binary_module_guard "$suite_package" "$scratch" || { rc=$?; cleanup_suite_setup_bg; exit "$rc"; } # 75: fetch failed, no test ran
  join_web_bundles_bg || { rc=$?; cleanup_suite_setup_bg; exit "$rc"; }
  local build_log build_status=0 target_name
  # On Xcode 27+ (SwiftBuild), each test target links its own `<Target>.xctest` bundle under
  # `.build/out/Products/<Config>`. Build only the test target(s) our filters can reach instead
  # of `--build-tests` (all 96 test targets / ~15k tasks in CmuxNext), then discover and run
  # directly against those built bundles via run_swift_test_bundle.py. Falls back to
  # `--build-tests` on Linux, sanitizers, native/Xcode 26 build layouts, or ambiguous filters.
  if [ -n "$targeted_targets_pid" ]; then
    wait "$targeted_targets_pid" || true
    targeted_targets_pid=""
    if [ -f "$targeted_targets_file" ]; then
      while IFS= read -r target_name; do
        [ -n "$target_name" ] && targeted_targets+=("$target_name")
      done < "$targeted_targets_file"
      rm -f "$targeted_targets_file"
      targeted_targets_file=""
    fi
    if [ "${#targeted_targets[@]}" -gt 0 ]; then
      if declare -F swiftpm_cached_bin_path >/dev/null 2>&1; then
        targeted_bin_path="$(CMUX_SWIFTPM__SWIFT_VERSION_B64="$suite_swift_ver_b64" swiftpm_cached_bin_path "$suite_package" "${configuration[@]}" 2>/dev/null || true)"
      else
        targeted_bin_path="$(swift build "${configuration[@]}" --package-path "$suite_package" --show-bin-path 2>/dev/null || true)"
      fi
      if [[ "$targeted_bin_path" == */out/Products/* ]]; then
        local swift_test_bin=""
        swift_test_bin="$(xcrun --find swift-test 2>/dev/null || true)"
        targeted_xctest_tool="$(xcrun --find xctest 2>/dev/null || true)"
        targeted_platform_path="$(xcrun --sdk macosx --show-sdk-platform-path 2>/dev/null || true)"
        targeted_sdk_path="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
        if [ -n "$swift_test_bin" ]; then
          targeted_xctest_helper="$(dirname "$swift_test_bin")/../libexec/swift/pm/swiftpm-xctest-helper"
          targeted_testing_helper="$(dirname "$swift_test_bin")/../libexec/swift/pm/swiftpm-testing-helper"
        fi
        if [ -x "$targeted_xctest_tool" ] && [ -x "$targeted_xctest_helper" ] && [ -x "$targeted_testing_helper" ] \
          && [ -d "$targeted_platform_path" ] \
          && grep -q -- '"--list"' scripts/ci/run_swift_test_bundle.py 2>/dev/null; then
          targeted_build=1
        fi
      fi
    fi
  fi
  local skip_update_args=()
  if [ "${CMUX_SWIFTPM_SKIP_UPDATE:-1}" != 0 ] && [ -f "$suite_package/Package.resolved" ]; then
    skip_update_args=(--skip-update)
  fi
  if [ "$targeted_build" = 1 ]; then
    local targeted_fw_snapshot=""
    warm_all_tests_ready() {
      local min_n="${CMUX_SWIFT_SUITE_WARM_BUILD_TESTS_MIN_TARGETS:-4}"
      local target declared_count=0
      [[ "$min_n" =~ ^[1-9][0-9]*$ ]] || return 1
      [ "${#targeted_targets[@]}" -ge "$min_n" ] || return 1
      [ -d "$targeted_bin_path" ] || return 1
      while IFS= read -r target; do
        [ -n "$target" ] || continue
        [ -d "$targeted_bin_path/$target.xctest" ] || return 1
        declared_count=$((declared_count + 1))
      done < <(python3 scripts/ci/swift_static_suites.py test-targets "$suite_package" 2>/dev/null || true)
      [ "$declared_count" -gt 0 ]
    }
    build_suite_targets_individually() {
      local t s=0 idx=0 total="${#targeted_targets[@]}"
      if [ -n "$targeted_fw_snapshot" ]; then
        rm -rf "$targeted_fw_snapshot"
        targeted_fw_snapshot=""
      fi
      : > "$build_log"
      for t in "${targeted_targets[@]}"; do
        idx=$((idx + 1))
        echo "Building target $t ($suite_package)"
        swift build --target "$t" "${configuration[@]}" ${skip_update_args[@]+"${skip_update_args[@]}"} --package-path "$suite_package" < /dev/null 2>&1 \
          | tee -a "$build_log" || {
            s=$?
            if [ -n "$targeted_fw_snapshot" ]; then
              rm -rf "$targeted_fw_snapshot"
              targeted_fw_snapshot=""
            fi
            return "$s"
          }
        if [ "$total" -gt 1 ] && [ "$idx" -lt "$total" ]; then
          [ -n "$targeted_fw_snapshot" ] || targeted_fw_snapshot="$(swiftpm_mk_fw_snapshot_dir "$targeted_bin_path")"
          swiftpm_snapshot_frameworks "$targeted_bin_path" "$targeted_fw_snapshot"
        fi
      done
      if [ -n "$targeted_fw_snapshot" ]; then
        swiftpm_restore_frameworks "$targeted_bin_path" "$targeted_fw_snapshot"
        rm -rf "$targeted_fw_snapshot"
        targeted_fw_snapshot=""
      fi
      return 0
    }
    build_suite_targets() {
      if warm_all_tests_ready; then
        echo "Warm slot has all test bundles for $suite_package: collapsing ${#targeted_targets[@]} targeted builds into one swift build --build-tests"
        : > "$build_log"
        if swift build --build-tests "${configuration[@]}" ${skip_update_args[@]+"${skip_update_args[@]}"} --package-path "$suite_package" < /dev/null 2>&1 \
            | tee "$build_log"; then
          return 0
        fi
        echo "::warning title=Warm --build-tests fallback::$suite_package: single-pass --build-tests failed; falling back to ${#targeted_targets[@]} targeted build(s)"
      fi
      build_suite_targets_individually
    }
    echo "::group::swift build --target (${targeted_targets[*]}) ${configuration[*]} $suite_package"
    build_status=0
    build_log="$(mktemp -t swift-suite-build.XXXXXX)"
    build_suite_targets || build_status=$?
    if [ "$build_status" -ne 0 ] && swiftpm_unverified_build "$scratch"; then
      if swiftpm_manifest_missing_dep_failure "$build_log" && ! swiftpm_stale_module_failure "$build_log"; then
        echo "::error title=Missing Package.swift dependency::$suite_package: SwiftBuild reported an undeclared target dependency; skipping clean rebuild because purging .build cannot fix Package.swift"
      else
        echo "::warning title=Unfinished warm build::$suite_package: the build failed on the .build an unfinished step left; building again from clean outputs"
        swiftpm_purge_build_outputs "$scratch"
        swiftpm_binary_module_guard "$suite_package" "$scratch" || exit $? # 75: fetch failed, no test ran
        build_status=0
        build_suite_targets || build_status=$?
      fi
    elif [ "$build_status" -ne 0 ] && swiftpm_stale_module_failure "$build_log"; then
      echo "::warning title=Stale precompiled module::$suite_package: the warm build read a stale explicit module; building again from clean outputs"
      swiftpm_purge_build_outputs "$scratch"
      swiftpm_binary_module_guard "$suite_package" "$scratch" || exit $? # 75: fetch failed, no test ran
      build_status=0
      build_suite_targets || build_status=$?
    fi
    if [ "$build_status" -ne 0 ]; then
      cleanup_suite_setup_bg
      [ -z "$targeted_fw_snapshot" ] || rm -rf "$targeted_fw_snapshot"
      record_suite_outcome compile "$build_status" "$build_log"
      exit "$build_status"
    fi
    [ -z "$targeted_fw_snapshot" ] || rm -rf "$targeted_fw_snapshot"
    rm -f "$build_log"
    for target_name in "${targeted_targets[@]}"; do
      if [ -d "$targeted_bin_path/$target_name.xctest" ]; then
        targeted_bundle_args+=(--bundle "$targeted_bin_path/$target_name.xctest")
      else
        targeted_build=0
        targeted_bundle_args=()
        echo "::warning title=Targeted build fallback::$suite_package: $target_name.xctest not found in $targeted_bin_path; falling back to --build-tests"
        break
      fi
    done
    if [ "$targeted_build" = 1 ]; then
      targeted_all_tests="$(mktemp -t swift-suite-all-tests.XXXXXX)"
      targeted_xctest_tests="$(mktemp -t swift-suite-xctest-tests.XXXXXX)"
      record_built_ref "$suite_package"
    fi
    echo "::endgroup::"
  fi
  if [ "$targeted_build" != 1 ]; then
  echo "::group::swift build --build-tests ${configuration[*]} $suite_package"
  build_status=0
  build_log="$(mktemp -t swift-suite-build.XXXXXX)"
  swift build --build-tests "${configuration[@]}" ${skip_update_args[@]+"${skip_update_args[@]}"} --package-path "$suite_package" < /dev/null 2>&1 \
    | tee "$build_log" || build_status=$?
  # Backstop for a stale module the guard did not see (a header outside a
  # binary target), or for a failed build on a .build an unfinished step left
  # (swiftpm_unverified_build): one build from clean outputs, as a cold slot would do.
  if [ "$build_status" -ne 0 ] && swiftpm_unverified_build "$scratch"; then
    if swiftpm_manifest_missing_dep_failure "$build_log" && ! swiftpm_stale_module_failure "$build_log"; then
      echo "::error title=Missing Package.swift dependency::$suite_package: SwiftBuild reported an undeclared target dependency; skipping clean rebuild because purging .build cannot fix Package.swift"
    else
      echo "::warning title=Unfinished warm build::$suite_package: the build failed on the .build an unfinished step left; building again from clean outputs"
      swiftpm_purge_build_outputs "$scratch"
      swiftpm_binary_module_guard "$suite_package" "$scratch" || exit $? # 75: fetch failed, no test ran
      build_status=0
      swift build --build-tests "${configuration[@]}" --package-path "$suite_package" < /dev/null 2>&1 | tee "$build_log" || build_status=$?
    fi
  elif [ "$build_status" -ne 0 ] && swiftpm_stale_module_failure "$build_log"; then
    echo "::warning title=Stale precompiled module::$suite_package: the warm build read a stale explicit module; building again from clean outputs"
    swiftpm_purge_build_outputs "$scratch"
    swiftpm_binary_module_guard "$suite_package" "$scratch" || exit $? # 75: fetch failed, no test ran
    build_status=0
    swift build --build-tests "${configuration[@]}" --package-path "$suite_package" < /dev/null 2>&1 | tee "$build_log" || build_status=$?
  fi
  if [ "$build_status" -ne 0 ]; then
    cleanup_suite_setup_bg
    record_suite_outcome compile "$build_status" "$build_log"
    exit "$build_status"
  fi
  rm -f "$build_log"
  record_built_ref "$suite_package"
  echo "::endgroup::"
  fi
  fi
  # On Linux, SwiftPM builds one ELF *PackageTests.xctest binary under .build/<triple>/<config>.
  # Discover and run filters directly against it via run_swift_test_bundle.py --linux-binary to skip
  # SwiftPM `[0/1] Planning build` on `swift test list` and every `swift test --skip-build --filter`.
  local linux_direct_xctest=0 linux_xctest_bin=""
  if [ "$lane_os" = Linux ] && [ "$targeted_build" != 1 ] && [ "${CMUX_SWIFT_LINUX_DIRECT_XCTEST:-1}" != 0 ] \
      && grep -q -- '--linux-binary' scripts/ci/run_swift_test_bundle.py 2>/dev/null; then
    local linux_cfg="${CMUX_SWIFT_SUITE_CONFIGURATION:-debug}" linux_bins=() cand_bin=""
    for cand_bin in "$scratch"/x86_64-unknown-linux-gnu/"$linux_cfg"/*PackageTests.xctest \
                    "$scratch"/aarch64-unknown-linux-gnu/"$linux_cfg"/*PackageTests.xctest; do
      [ -f "$cand_bin" ] && [ -x "$cand_bin" ] && linux_bins+=("$cand_bin")
    done
    if [ "${#linux_bins[@]}" -eq 0 ] && declare -F swiftpm_cached_bin_path >/dev/null 2>&1; then
      local linux_bp=""
      linux_bp="$(CMUX_SWIFTPM__SWIFT_VERSION_B64="${suite_swift_ver_b64:-}" swiftpm_cached_bin_path "$suite_package" "${configuration[@]}" 2>/dev/null || true)"
      if [ -n "$linux_bp" ] && [ -d "$linux_bp" ]; then
        for cand_bin in "$linux_bp"/*PackageTests.xctest; do
          [ -f "$cand_bin" ] && [ -x "$cand_bin" ] && linux_bins+=("$cand_bin")
        done
      fi
    fi
    if [ "${#linux_bins[@]}" -eq 1 ]; then
      linux_xctest_bin="${linux_bins[0]}"
      targeted_all_tests="$(mktemp -t swift-suite-all-tests.XXXXXX)"
      targeted_xctest_tests="$(mktemp -t swift-suite-xctest-tests.XXXXXX)"
      linux_direct_xctest=1
    fi
  fi
  # swift build copies String Catalogs into the resource bundles uncompiled; without the
  # compiled <lang>.lproj tables, localization suites fail (cmux-next.yml runs the same step).
  # (xcstringstool is Xcode's: on Linux the listed packages have no catalogs, and their CI job proves it.)
  local catalogs_pid="" catalogs_log="" catalogs_rc=0
  if [ "$lane_os" != Linux ] && [ -x scripts/cmux-next/compile-string-catalogs.sh ]; then
    catalogs_log="$(mktemp -t swift-suite-catalogs.XXXXXX)"
    (cd "$suite_package" && CMUX_SWIFT_BIN_PATH="$targeted_bin_path" "$OLDPWD/scripts/cmux-next/compile-string-catalogs.sh") > "$catalogs_log" 2>&1 < /dev/null &
    catalogs_pid=$!
  fi
  # One build serves every suite. Each suite runs in its own `swift test` so the
  # summary has a result per suite and one failure does not hide the others.
  # A suite none of whose tests ran (a trait skipped them: no display, no
  # pasteboard) reads "skipped", never "passed": Swift Testing's own summary
  # counts skipped tests, so a headless worker printed "passed" for suites
  # that never ran (aws-m4pro-6, 2026-10-26). CMUX_TEST_REQUIRE_GUI=1 (a job
  # that asked for a GUI session) fails on any skip.
  # A suite the lane named that ran none of its tests is no result, and a test
  # skipped because this tree's cmux-tui is missing ("needs the same-tree
  # cmux-tui", the live-daemon suites' trait) is no result too: either fails the
  # step, never "passed" or a green "skipped". The line says "required tests did
  # not run", which the per-test classifier (test_reds) reads as a run that is not whole, so
  # the base-red excuse never excuses it.
  # A suite that ran none of its tests because every one of them needs a display is not a result either
  # way, and display tests gate nothing (Leo, 2026-10-31: "i dont like doing display tests anymore"): it
  # reads "skipped (needs a display)" with a notice and does not fail a step whose other suites ran, unless the
  # step asked for a display (CMUX_TEST_REQUIRE_GUI=1, or cmux-ci's --display marks it CMUX_CI_DISPLAY_ROUTED=1).
  # A step in which no suite ran at all has no answer for whoever named the suites: it exits 77 (nothing ran, no
  # result) and one line says why. The suites a change picks for a pull request run in swift-test-fleet-step.sh,
  # which only reports them as not run.
  join_web_bundles_bg || { rc=$?; cleanup_suite_setup_bg; exit "$rc"; }
  join_cmux_tui_bg || { rc=$?; cleanup_suite_setup_bg; exit "$rc"; }
  local each_found
  each_found="$(mktemp -t swift-suite-each.XXXXXX)"
  expand_each_filters "$suite_package"
  if [ -n "$catalogs_pid" ]; then
    wait "$catalogs_pid" || catalogs_rc=$?
    catalogs_pid=""
    [ ! -s "$catalogs_log" ] || cat "$catalogs_log"
    rm -f "$catalogs_log"
    catalogs_log=""
    if [ "$catalogs_rc" -ne 0 ]; then
      exit "$catalogs_rc"
    fi
  fi
  local log filter status started result failed=0 first_failure_status=0 display_only=0 ran_suites="$prism_hit_count" not_run_why=""
  local rows=(${prism_hit_rows[@]+"${prism_hit_rows[@]}"})
  local ran skipped reason reasons daemon_skips display_skips hint display_step_skips product_name product=()
  local suite_package_abs=""
  [ "$targeted_build" != 1 ] && [ "$linux_direct_xctest" != 1 ] || suite_package_abs="$(cd "$suite_package" && pwd -P)"
  for filter in "${suite_filters[@]}"; do
    echo "::group::swift test --filter $filter"
    log="$(mktemp -t swift-suite-test.XXXXXX)"
    started=$SECONDS
    status=0
    if [ "$targeted_build" = 1 ]; then
      CMUX_MAIN_THREAD_CHECKER="${CMUX_MAIN_THREAD_CHECKER:-off}" \
      python3 scripts/ci/hung_test_watchdog.py \
        --stall-seconds "${CMUX_SWIFT_TEST_STALL_SECONDS:-180}" \
        --timeout-seconds "${CMUX_SWIFT_PACKAGE_TEST_TIMEOUT_SECONDS:-900}" \
        --sample-seconds 5 --label "$filter" --log "$log" \
        -- python3 scripts/ci/run_swift_test_bundle.py "${targeted_bundle_args[@]}" \
          --xctest "$targeted_xctest_tool" --helper "$targeted_testing_helper" \
          --platform "$targeted_platform_path" --sdk "$targeted_sdk_path" \
          --cwd "$suite_package_abs" \
          --tests "$targeted_all_tests" --xctest-tests "$targeted_xctest_tests" \
          --filter "$(swift_filter "$filter")" < /dev/null || status=$?
    elif [ "$linux_direct_xctest" = 1 ]; then
      python3 scripts/ci/hung_test_watchdog.py \
        --stall-seconds "${CMUX_SWIFT_TEST_STALL_SECONDS:-180}" \
        --timeout-seconds "${CMUX_SWIFT_PACKAGE_TEST_TIMEOUT_SECONDS:-900}" \
        --sample-seconds 5 --label "$filter" --log "$log" \
        -- python3 scripts/ci/run_swift_test_bundle.py --linux-binary "$linux_xctest_bin" \
          --cwd "$suite_package_abs" \
          --tests "$targeted_all_tests" --xctest-tests "$targeted_xctest_tests" \
          --filter "$(swift_filter "$filter")" < /dev/null || status=$?
    else
      # Only the suite's own test bundle starts; without this every bundle of the package does (swift_test_product.py).
      product=()
      if [ -d "$suite_package/.build/out/Products/Debug" ]; then
        product_name="$(python3 scripts/ci/swift_test_product.py "$suite_package" "$filter")" || product_name=""
        [ -z "$product_name" ] || product=(--test-product "$product_name")
      fi
      python3 scripts/ci/hung_test_watchdog.py \
        --stall-seconds "${CMUX_SWIFT_TEST_STALL_SECONDS:-180}" \
        --timeout-seconds "${CMUX_SWIFT_PACKAGE_TEST_TIMEOUT_SECONDS:-900}" \
        --sample-seconds 5 --label "$filter" --log "$log" \
        -- swift test "${configuration[@]}" --package-path "$suite_package" --skip-build ${product[@]+"${product[@]}"} --filter "$(swift_filter "$filter")" < /dev/null || status=$?
    fi
    if toolchain_mismatch "$log" "$filter in $suite_package"; then
      [ "$status" -ne 0 ] || status=1
    elif [ "$status" -eq 0 ]; then
      python3 scripts/ci/require_swift_test_execution.py --log "$log" --skip-report "$log.skips" || status=$?
    fi
    echo "::endgroup::"
    ran=0 skipped=0 reasons=0 display_skips=0 hint="" display_step_skips=0
    # Read from the log itself, whatever the exit status or CMUX_TEST_REQUIRE_GUI: a failing test or a GUI
    # skip beside a missing-cmux-tui skip must not hide the no-result line.
    daemon_skips="$(grep -cE '(Test|Suite) .+ skipped: "needs the same-tree cmux-tui' "$log" || true)"
    if [ "$daemon_skips" -gt 0 ]; then
      echo "::error title=Swift suite no result::$filter in $suite_package: required tests did not run: tests skipped because this tree's cmux-tui is missing (CMUX_NEXT_TUI_TREE_PATH=${CMUX_NEXT_TUI_TREE_PATH:-unset}); no result, never a pass or a base red"
    fi
    if [ "$status" -eq 0 ]; then
      read -r ran skipped < "$log.skips"
      if [ "$skipped" -gt 0 ]; then
        while IFS= read -r reason; do
          echo "$filter: skipped $reason"
          reasons=$((reasons + 1))
          # The suites' own display traits: "the drag tests need a display", "needs an awake display ...",
          # "run on a GUI host", "no GUI login session". Whole words, as require_swift_test_execution.py reads them.
          if printf '%s' "$reason" | grep -qiwE 'displays?|screens?|GUI'; then display_skips=$((display_skips + 1)); fi
        done < <(tail -n +2 "$log.skips")
      fi
      if [ "$skipped" -gt 0 ] && [ "${CMUX_TEST_REQUIRE_GUI:-}" = 1 ]; then
        status=1
      elif [ "$skipped" -gt 0 ] && [ "$ran" -gt 0 ] && [ "${CMUX_CI_DISPLAY_ROUTED:-}" = 1 ]; then
        # A display step is evidence only when every test it names ran: a skip ("no reason given" included,
        # as `.enabled(if: NSScreen.main != nil)` gives) fails the suite. A suite that ran none is "no result" below.
        status=1 display_step_skips=1
      fi
    fi
    rm -f "$log.skips"
    if [ "$status" -eq 0 ] && [ "$ran" -eq 0 ] && [ "$daemon_skips" -eq 0 ] && [ "$reasons" -gt 0 ] &&
       [ "$display_skips" -eq "$reasons" ] && [ "${CMUX_TEST_REQUIRE_GUI:-}" != 1 ] &&
       [ "${CMUX_CI_DISPLAY_ROUTED:-}" != 1 ]; then
      display_only=$((display_only + 1))
      result="skipped (needs a display)"
      echo "::notice title=Swift suite needs a display::$filter in $suite_package: none of its $skipped tests ran (each needs a display). Run it on a display worker with cmux-ci run --display"
    elif [ "$status" -eq 0 ] && [ "$ran" -eq 0 ] && [ "$daemon_skips" -eq 0 ] && [ "$skipped" -gt 0 ] &&
         grep -qxF -- "$filter" "$each_found"; then
      result="skipped (all $skipped skipped)"
      echo "::notice title=Swift suite skipped::$(filter_label "$filter") in $suite_package: its own traits skipped all $skipped of its tests; each: found it, so it does not fail the step"
    elif [ "$status" -eq 0 ] && { [ "$ran" -eq 0 ] || [ "$daemon_skips" -gt 0 ]; }; then
      failed=$((failed + 1))
      status=1
      [ "$first_failure_status" -ne 0 ] || first_failure_status="$status"
      if [ "$daemon_skips" -gt 0 ]; then
        result="no result (no cmux-tui)"
      else
        result="no result (0 ran)"
        # cmux-ci run --display sends a step to a display worker and marks it CMUX_CI_DISPLAY_ROUTED=1 (the
        # suite list is display_suites.py under scripts/ci, which this lane never runs); the lane's hint is
        # for a step routing did not reach.
        if [ "$display_skips" -gt 0 ] && [ "${CMUX_CI_DISPLAY_ROUTED:-}" = 1 ]; then
          hint="; this suite needs a display and was sent to a display worker, whose console session was lost (locked or logged out)"
        elif [ "$display_skips" -gt 0 ]; then
          hint="; this suite needs a display; rerun with CMUX_TEST_REQUIRE_GUI=1 (or cmux-ci run --display)"
        fi
        echo "::error title=Swift suite no result::$filter in $suite_package: required tests did not run: none of its $skipped tests ran (all skipped)$hint; no result, never a pass or a base red"
      fi
    elif [ "$status" -eq 0 ] && [ "$skipped" -gt 0 ]; then
      result="passed, $skipped skipped"
    elif [ "$status" -eq 0 ]; then
      result=passed
      prism_passed_filters+=("$filter")
    elif [ "$skipped" -gt 0 ] && [ "${CMUX_TEST_REQUIRE_GUI:-}" = 1 ]; then
      failed=$((failed + 1))
      [ "$first_failure_status" -ne 0 ] || first_failure_status="$status"
      result="failed ($skipped skipped)"
      echo "::error title=Swift suite skipped::$filter in $suite_package: $skipped tests skipped with CMUX_TEST_REQUIRE_GUI=1"
    elif [ "$display_step_skips" = 1 ]; then
      failed=$((failed + 1))
      [ "$first_failure_status" -ne 0 ] || first_failure_status="$status"
      result="failed ($skipped skipped)"
      echo "::error title=Swift suite skipped on a display step::$filter in $suite_package: $skipped tests skipped on a display step (cmux-ci run --display); it is on-screen evidence only when every test ran"
    else
      failed=$((failed + 1))
      [ "$first_failure_status" -ne 0 ] || first_failure_status="$status"
      if [ "$status" -eq 124 ]; then result="stalled/timeout"; else result="failed (exit $status)"; fi
      echo "::error title=Swift suite failed::$filter in $suite_package: $result after $((SECONDS - started))s"
    fi
    if [ "$status" -ne 0 ]; then
      record_suite_outcome assertion "$status" "$log"
    fi
    [ "$ran" -eq 0 ] || ran_suites=$((ran_suites + 1))
    rows+=("$(printf '%-48s %-24s %6ss' "$(filter_label "$filter")" "$result" "$((SECONDS - started))")")
  done
  if [ "${#prism_passed_filters[@]}" -gt 0 ] && [ -n "$suite_prism_state" ] && [ -s "$suite_prism_state" ] && [ -f scripts/ci/reuse_package_results.py ]; then
    python3 -I scripts/ci/reuse_package_results.py --repo . --state "$suite_prism_state" --suite-record "${prism_passed_filters[@]}" >/dev/null 2>&1 || true
  fi
  rm -f ${suite_prism_state:+"$suite_prism_state"} ${suite_prism_hits:+"$suite_prism_hits"}
  rows+=(${absent_rows[@]+"${absent_rows[@]}"})
  local table total_suites=$((${#suite_filters[@]} + prism_hit_count))
  table="$(printf '%-48s %-24s %7s\n' suite result time; printf '%s\n' "${rows[@]}")"
  printf 'Swift suite results (%s):\n%s\n' "$suite_package" "$table"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '### Swift suites (%s)\n\n```\n%s\n```\n' "$suite_package" "$table" >> "$GITHUB_STEP_SUMMARY"
  fi
  if [ "$failed" -ne 0 ]; then
    echo "$failed of $total_suites suites failed or gave no result."
    exit "$first_failure_status"
  fi
  if [ "$ran_suites" -eq 0 ]; then
    not_run_why="its own traits skipped every test (the reasons are above)"
    [ "$display_only" -ne "$total_suites" ] || not_run_why="needs a display; run it with cmux-ci run --display"
    echo "::error title=No suite ran::0 of $total_suites suites ran: $not_run_why (required tests did not run: no result, exit 77)"
    [ -z "${GITHUB_STEP_SUMMARY:-}" ] || printf '0 of %s suites ran: %s\n' "$total_suites" "$not_run_why" >> "$GITHUB_STEP_SUMMARY"
    exit 77
  fi
  if [ "$ran_suites" -lt "$((total_suites - display_only))" ]; then
    echo "$ran_suites of $total_suites suites passed; $((total_suites - ran_suites)) skipped (their own traits, not gating)."
  elif [ "$display_only" -gt 0 ]; then
    echo "$((total_suites - display_only)) of $total_suites suites passed; $display_only skipped (needs a display, not gating)."
  else
    if [ "$prism_hit_count" -gt 0 ]; then
      echo "All $total_suites suites passed ($prism_hit_count cached via prismd)."
    else
      echo "All $total_suites suites passed."
    fi
    record_suite_outcome passed 0
  fi
}

# compile_one LOG SWIFT_BUILD_ARGS...: one `swift build` into LOG (and the step
# log), built again from clean outputs when it read a stale explicit module or
# failed on an unfinished step's .build (the backstops run_suite has). Returns
# the build's status.
compile_one() {
  local log="$1" status=0
  shift
  swift build "$@" < /dev/null 2>&1 | tee "$log" || status=$?
  if [ "$status" -ne 0 ] && { swiftpm_stale_module_failure "$log" || { swiftpm_unverified_build "$compile_scratch" && ! swiftpm_manifest_missing_dep_failure "$log"; }; }; then
    echo "::warning title=Stale precompiled module::the warm build read a stale explicit module or an unfinished step's .build; building again from clean outputs"
    swiftpm_purge_build_outputs "$compile_scratch"
    swiftpm_binary_module_guard "$compile_pkgdir" "$compile_scratch" || exit $? # 75: fetch failed, nothing compiled
    status=0
    swift build "$@" < /dev/null 2>&1 | tee "$log" || status=$?
  fi
  return "$status"
}

run_compile_tests() {
  local changed="$work/compile-tests-changed.txt" plan="$work/compile-tests-plan.txt"
  if [ "$compile_base" = --all ]; then
    git ls-files > "$changed" || exit 3
    echo "compile-tests: planning from all tracked paths"
  else
    # The merge base may be missing from a shallow step checkout: fetch that one commit.
    if ! git cat-file -e "$compile_base^{commit}" 2>/dev/null; then
      local depth=()
      [ "$(git rev-parse --is-shallow-repository)" = true ] && depth=(--depth=1)
      git fetch --no-recurse-submodules --no-tags --no-write-fetch-head ${depth[@]+"${depth[@]}"} \
        "$(git remote get-url origin 2>/dev/null || echo https://github.com/manaflow-ai/cmux.git)" "$compile_base" \
        || { echo "compile-tests: could not fetch the merge base $compile_base" >&2; exit 3; }
    fi
    git diff --no-renames --name-only "$compile_base" HEAD > "$changed" \
      || { echo "compile-tests: no diff from $compile_base" >&2; exit 3; }
    echo "compile-tests: $(wc -l < "$changed" | tr -d ' ') files changed since ${compile_base:0:12}"
  fi
  python3 scripts/ci/compile_test_plan.py --changed-files "$changed" ${compile_skip[@]+"${compile_skip[@]}"} > "$plan" \
    || { echo "compile-tests: compile_test_plan.py failed" >&2; exit 3; }
  if [ ! -s "$plan" ]; then
    echo "compile-tests: the change reaches no test target; nothing to compile."
    return 0
  fi
  echo "compile-tests plan (package, then its test targets; none listed is every one):"
  sed 's/^/  /' "$plan"
  select_xcode
  echo "Xcode: $DEVELOPER_DIR"
  local words target status started failed=0 rows=() builds submodules submodule refused
  local testability_args=(-Xswiftc -enable-testing)
  local ct_dir
  ct_dir="$(mktemp -d "${TMPDIR:-/tmp}/swift-compile-tests.XXXXXX")"

  # Compile one planned package, writing its summary rows to $1 and its failure count to $2.
  # Returns non-zero only on setup/infrastructure failure (e.g. exit 75 from swiftpm_binary_module_guard).
  compile_tests_one_package() {
    local row_file="$1" fail_file="$2" skip_shared_prereqs="$3"
    shift 3
    local pkg_words=("$@")
    local compile_pkgdir="${pkg_words[0]}"
    local compile_scratch="$compile_pkgdir/.build"
    local debug_args=(${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"})
    local collapse_threshold="${CMUX_COMPILE_TESTS_ALL_THRESHOLD:-8}"
    local log pkg_failed=0 pkg_rows=() target status started refused builds
    local planned_targets=()
    if [ "${#pkg_words[@]}" -gt 1 ]; then
      planned_targets=("${pkg_words[@]:1}")
    else
      planned_targets=(--build-tests)
    fi

    # Fail-open cross-commit prismd L1 AC check (1-RTT POST /v1/ac/has via reuse_package_results.py)
    # BEFORE GhosttyKit, web bundle builds, submodule init, binary-module guard, and swift build.
    local ct_prism_state="" ct_prism_hits="" ct_prism_hit_rows=() ct_prism_record_filters=()
    if [ -f scripts/ci/reuse_package_results.py ] && [ "${CMUX_PRISMD_DISABLE:-0}" != 1 ] && [ "${CMUX_PACKAGE_REUSE_NO_PRISM_CACHE:-0}" != 1 ]; then
      ct_prism_state="$(mktemp -t swift-compile-tests-prism-state.XXXXXX)"
      ct_prism_hits="$(mktemp -t swift-compile-tests-prism-hits.XXXXXX)"
      local ct_prism_filter_args=(--filter "compile-tests:build-tests") ct_t
      for ct_t in "${planned_targets[@]}"; do
        if [ "$ct_t" != --build-tests ]; then
          ct_prism_filter_args+=(--filter "compile-tests:target:$ct_t")
        fi
      done
      local ct_prism_cmd=(python3 -I scripts/ci/reuse_package_results.py --suite-check
        --repo . --package "$compile_pkgdir"
        --state "$ct_prism_state" --hits-out "$ct_prism_hits"
        --suite-config debug
        --suite-debug-info "${CMUX_SWIFT_TEST_DEBUG_INFO:-}"
        --suite-index-store "${CMUX_SWIFT_TEST_INDEX_STORE:-}"
        --suite-sanitize "${CMUX_SWIFT_SANITIZE:-}"
        "${ct_prism_filter_args[@]}")
      if [ -f scripts/ci/run_with_timeout.py ]; then
        CMUX_CI_DISPLAY_ROUTED=0 python3 scripts/ci/run_with_timeout.py --timeout-seconds 15 -- "${ct_prism_cmd[@]}" >/dev/null 2>&1 || : > "$ct_prism_hits"
      else
        CMUX_CI_DISPLAY_ROUTED=0 "${ct_prism_cmd[@]}" >/dev/null 2>&1 || : > "$ct_prism_hits"
      fi
      if [ -s "$ct_prism_hits" ]; then
        if grep -qxF -- "compile-tests:build-tests" "$ct_prism_hits"; then
          if [ "${#planned_targets[@]}" -eq 1 ] && [ "${planned_targets[0]}" = --build-tests ]; then
            pkg_rows+=("$(printf '%-34s %-30s %-10s %6ss' "${compile_pkgdir##*/}" "build-tests" "compiled (prismd)" 0)")
          elif [[ "$collapse_threshold" =~ ^[1-9][0-9]*$ ]] && [ "${#planned_targets[@]}" -ge "$collapse_threshold" ]; then
            pkg_rows+=("$(printf '%-34s %-30s %-10s %6ss' "${compile_pkgdir##*/}" "build-tests (${#planned_targets[@]} targets)" "compiled (prismd)" 0)")
          else
            for ct_t in "${planned_targets[@]}"; do
              pkg_rows+=("$(printf '%-34s %-30s %-10s %6ss' "${compile_pkgdir##*/}" "${ct_t#--}" "compiled (prismd)" 0)")
            done
          fi
          echo "compile-tests: $compile_pkgdir reused from prismd L1 AC (compile-tests:build-tests)"
          rm -f "$ct_prism_state" "$ct_prism_hits"
          printf '%s\n' "${pkg_rows[@]}" > "$row_file"
          printf '0\n' > "$fail_file"
          return 0
        fi
        local ct_remaining=()
        for ct_t in "${planned_targets[@]}"; do
          if [ "$ct_t" != --build-tests ] && grep -qxF -- "compile-tests:target:$ct_t" "$ct_prism_hits"; then
            ct_prism_hit_rows+=("$(printf '%-34s %-30s %-10s %6ss' "${compile_pkgdir##*/}" "${ct_t#--}" "compiled (prismd)" 0)")
          else
            ct_remaining+=("$ct_t")
          fi
        done
        if [ "${#ct_remaining[@]}" -eq 0 ] && [ "${#ct_prism_hit_rows[@]}" -gt 0 ]; then
          pkg_rows+=("${ct_prism_hit_rows[@]}")
          echo "compile-tests: $compile_pkgdir (${#ct_prism_hit_rows[@]} target(s)) reused from prismd L1 AC"
          rm -f "$ct_prism_state" "$ct_prism_hits"
          printf '%s\n' "${pkg_rows[@]}" > "$row_file"
          printf '0\n' > "$fail_file"
          return 0
        fi
        if [ "${#ct_prism_hit_rows[@]}" -gt 0 ]; then
          echo "compile-tests: $compile_pkgdir reused ${#ct_prism_hit_rows[@]} target(s) from prismd L1 AC; compiling ${#ct_remaining[@]} remaining"
          planned_targets=("${ct_remaining[@]}")
        fi
      fi
      rm -f "$ct_prism_hits"
    fi

    log="$(mktemp -t swift-compile-tests.XXXXXX)"
    if [ "$skip_shared_prereqs" != 1 ]; then
      if grep -q 'GhosttyKit\.xcframework' "$compile_pkgdir/Package.swift"; then
        ensure_ghosttykit || { rm -f "$log" ${ct_prism_state:+"$ct_prism_state"}; return $?; }
      fi
    fi
    local compile_web_pid="" compile_web_log=""
    if [ "$compile_pkgdir" = Packages/macOS/CmuxNext ]; then
      if [ "${CMUX_PACKAGE_LANE_OVERLAP_SETUP:-1}" != 0 ]; then
        compile_web_log="$(mktemp -t swift-compile-web.XXXXXX)"
        ( ensure_web_bundles ) >"$compile_web_log" 2>&1 &
        compile_web_pid=$!
      else
        ensure_web_bundles || { rm -f "$log" ${ct_prism_state:+"$ct_prism_state"}; return $?; }
      fi
    fi
    if [ "$skip_shared_prereqs" != 1 ]; then
      # A fleet step checks the commit out with every submodule deinitialized:
      # populate the ones this package reaches (run-swift-testing-suites.sh does too).
      local submodules=() submodule
      while IFS= read -r submodule; do
        [ -n "$(ls -A "$submodule" 2>/dev/null)" ] || submodules+=("$submodule")
      done < <(python3 scripts/ci/swift_package_submodules.py "$PWD" "$compile_pkgdir")
      if [ "${#submodules[@]}" -gt 0 ]; then
        git submodule update --init --depth 1 -- "${submodules[@]}" || {
          local sm_rc=$?
          if [ -n "$compile_web_pid" ]; then kill "$compile_web_pid" 2>/dev/null || true; wait "$compile_web_pid" 2>/dev/null || true; rm -f "$compile_web_log"; fi
          rm -f "$log" ${ct_prism_state:+"$ct_prism_state"}
          return "$sm_rc"
        }
      fi
    fi
    swiftpm_binary_module_guard "$compile_pkgdir" "$compile_scratch" || {
      local rc=$?
      if [ -n "$compile_web_pid" ]; then kill "$compile_web_pid" 2>/dev/null || true; wait "$compile_web_pid" 2>/dev/null || true; rm -f "$compile_web_log"; fi
      rm -f "$log" ${ct_prism_state:+"$ct_prism_state"}
      return "$rc"
    } # 75: fetch failed, nothing compiled
    if [ -n "$compile_web_pid" ]; then
      local web_rc=0
      wait "$compile_web_pid" || web_rc=$?
      [ ! -s "$compile_web_log" ] || cat "$compile_web_log"
      rm -f "$compile_web_log"
      if [ "$web_rc" -ne 0 ]; then rm -f "$log" ${ct_prism_state:+"$ct_prism_state"}; return "$web_rc"; fi
    fi
    if [ "${#ct_prism_hit_rows[@]}" -gt 0 ]; then
      pkg_rows+=("${ct_prism_hit_rows[@]}")
    fi
    local collapsed_targets=()
    if [ "${#planned_targets[@]}" -gt 1 ] || [ "${planned_targets[0]}" != --build-tests ]; then
      builds=("${planned_targets[@]}")
      if [[ "$collapse_threshold" =~ ^[1-9][0-9]*$ ]] && [ "${#builds[@]}" -ge "$collapse_threshold" ]; then
        collapsed_targets=("${builds[@]}")
        echo "compile-tests: $compile_pkgdir has ${#collapsed_targets[@]} planned test targets (>= $collapse_threshold); compiling via single swift build --build-tests pass"
        started=$SECONDS
        status=0
        echo "::group::swift build --build-tests $compile_pkgdir (${#collapsed_targets[@]} planned targets)"
        compile_one "$log" --build-tests ${debug_args[@]+"${debug_args[@]}"} "${testability_args[@]}" --package-path "$compile_pkgdir" || status=$?
        echo "::endgroup::"
        if [ "$status" -eq 0 ]; then
          pkg_rows+=("$(printf '%-34s %-30s %-10s %6ss' "${compile_pkgdir##*/}" "build-tests (${#collapsed_targets[@]} targets)" compiled "$((SECONDS - started))")")
          ct_prism_record_filters+=("compile-tests:build-tests")
          local ct_rec_t
          for ct_rec_t in "${collapsed_targets[@]}"; do
            ct_prism_record_filters+=("compile-tests:target:$ct_rec_t")
          done
          builds=()
        else
          echo "::warning title=compile-tests::swift build --build-tests failed for $compile_pkgdir (exit $status); verifying the ${#collapsed_targets[@]} planned targets individually to isolate planned-target errors"
          builds=("${collapsed_targets[@]}")
        fi
      fi
    else
      builds=(--build-tests)
    fi
    for target in ${builds[@]+"${builds[@]}"}; do
      started=$SECONDS
      status=0
      refused=0
      if [ "$target" = --build-tests ]; then
        echo "::group::swift build --build-tests $compile_pkgdir"
        compile_one "$log" --build-tests ${debug_args[@]+"${debug_args[@]}"} "${testability_args[@]}" --package-path "$compile_pkgdir" || status=$?
      else
        echo "::group::swift build --target $target ($compile_pkgdir)"
        compile_one "$log" ${debug_args[@]+"${debug_args[@]}"} "${testability_args[@]}" --package-path "$compile_pkgdir" --target "$target" || status=$?
        # A SwiftPM that will not build one test target on its own: build them
        # all, once, in place of this package's remaining targets.
        if [ "$status" -ne 0 ] && grep -qiE "no (target|module) named|unknown target" "$log"; then
          echo "::warning title=compile-tests::swift build --target $target was refused; building every test target of $compile_pkgdir instead"
          refused=1
          target=--build-tests
          status=0
          compile_one "$log" --build-tests ${debug_args[@]+"${debug_args[@]}"} "${testability_args[@]}" --package-path "$compile_pkgdir" || status=$?
        fi
      fi
      echo "::endgroup::"
      if [ "$status" -eq 0 ]; then
        pkg_rows+=("$(printf '%-34s %-30s %-10s %6ss' "${compile_pkgdir##*/}" "${target#--}" compiled "$((SECONDS - started))")")
        if [ "$target" = --build-tests ]; then
          ct_prism_record_filters+=("compile-tests:build-tests")
          if [ "$refused" -eq 1 ]; then
            local ct_ref_t
            for ct_ref_t in "${builds[@]}"; do
              [ "$ct_ref_t" = --build-tests ] || ct_prism_record_filters+=("compile-tests:target:$ct_ref_t")
            done
          fi
        else
          ct_prism_record_filters+=("compile-tests:target:$target")
        fi
      else
        pkg_failed=$((pkg_failed + 1))
        pkg_rows+=("$(printf '%-34s %-30s %-10s %6ss' "${compile_pkgdir##*/}" "${target#--}" FAILED "$((SECONDS - started))")")
        echo "::error title=Test target did not compile::$compile_pkgdir: ${target#--} (exit $status)"
        # The verdict now, before any later setup can end the run.
        echo "compile-tests: a test target did not compile: ${compile_pkgdir##*/} ${target#--}"
      fi
      [ "$refused" -eq 0 ] || break
    done
    # Record cleanly compiled targets/build-tests in local prismd L1 AC (fail-open).
    if [ -n "$ct_prism_state" ] && [ -s "$ct_prism_state" ] && [ "${#ct_prism_record_filters[@]}" -gt 0 ] && [ -f scripts/ci/reuse_package_results.py ]; then
      CMUX_CI_DISPLAY_ROUTED=0 python3 -I scripts/ci/reuse_package_results.py         --repo . --state "$ct_prism_state" --suite-record "${ct_prism_record_filters[@]}" >/dev/null 2>&1 || true
    fi
    [ -z "$ct_prism_state" ] || rm -f "$ct_prism_state"
    # Record built-ref per package so a failure in another package never leaves this clean .build unverified.
    [ "$pkg_failed" -ne 0 ] || record_built_ref "$compile_pkgdir"
    rm -f "$log"
    if [ "${#pkg_rows[@]}" -gt 0 ]; then
      printf '%s\n' "${pkg_rows[@]}" > "$row_file"
    else
      : > "$row_file"
    fi
    printf '%s\n' "$pkg_failed" > "$fail_file"
    return 0
  }

  # Read the whole plan into memory so CmuxNext runs solo (full cores + web bundles) while independent
  # packages can compile in parallel without competing over stdin or repo-level git/GhosttyKit setup.
  local plan_lines=() line
  while IFS= read -r line; do
    [[ -n "${line// /}" ]] || continue
    plan_lines+=("$line")
  done < "$plan"

  local solo_indices=() par_indices=() idx=0
  for line in "${plan_lines[@]}"; do
    read -r -a words < <(printf '%s\n' "$line")
    if [ "${words[0]}" = Packages/macOS/CmuxNext ]; then
      solo_indices+=("$idx")
    else
      par_indices+=("$idx")
    fi
    idx=$((idx + 1))
  done

  local ct_jobs="${CMUX_COMPILE_TESTS_JOBS:-4}"
  if ! [[ "$ct_jobs" =~ ^[1-9][0-9]*$ ]]; then ct_jobs=1; fi
  local ct_per_job_budget=""
  if [[ "${CMUX_CI_CPU_BUDGET:-}" =~ ^[1-9][0-9]*$ ]]; then
    local by_grant=$((CMUX_CI_CPU_BUDGET / 2))
    [ "$by_grant" -ge 1 ] || by_grant=1
    [ "$by_grant" -ge "$ct_jobs" ] || ct_jobs="$by_grant"
    ct_per_job_budget=$((CMUX_CI_CPU_BUDGET / ct_jobs))
    [ "$ct_per_job_budget" -ge 1 ] || ct_per_job_budget=1
  fi
  if [ "${#par_indices[@]}" -le 1 ]; then
    ct_jobs=1
  elif [ "$ct_jobs" -gt "${#par_indices[@]}" ]; then
    ct_jobs="${#par_indices[@]}"
  fi

  # Run solo packages (e.g. Packages/macOS/CmuxNext) first with the full CPU grant.
  local setup_rc=0
  for idx in ${solo_indices[@]+"${solo_indices[@]}"}; do
    read -r -a words < <(printf '%s\n' "${plan_lines[$idx]}")
    compile_tests_one_package "$ct_dir/$idx.rows" "$ct_dir/$idx.fail" 0 "${words[@]}" || {
      setup_rc=$?
      rm -rf "$ct_dir"
      exit "$setup_rc"
    }
  done

  if [ "${#par_indices[@]}" -gt 0 ]; then
    if [ "$ct_jobs" -le 1 ]; then
      for idx in "${par_indices[@]}"; do
        read -r -a words < <(printf '%s\n' "${plan_lines[$idx]}")
        compile_tests_one_package "$ct_dir/$idx.rows" "$ct_dir/$idx.fail" 0 "${words[@]}" || {
          setup_rc=$?
          rm -rf "$ct_dir"
          exit "$setup_rc"
        }
      done
    else
      # Initialize shared repo-level prerequisites (GhosttyKit, git submodules) once before fan-out
      # so parallel package compiles never race on git submodule update or GhosttyKit extraction.
      local need_ghostty=0 all_submodules=() sub_seen=" "
      for idx in "${par_indices[@]}"; do
        read -r -a words < <(printf '%s\n' "${plan_lines[$idx]}")
        if grep -q 'GhosttyKit\.xcframework' "${words[0]}/Package.swift"; then need_ghostty=1; fi
        while IFS= read -r submodule; do
          [ -n "$submodule" ] || continue
          if [ -z "$(ls -A "$submodule" 2>/dev/null)" ] && [[ "$sub_seen" != *" $submodule "* ]]; then
            sub_seen+="$submodule "
            all_submodules+=("$submodule")
          fi
        done < <(python3 scripts/ci/swift_package_submodules.py "$PWD" "${words[0]}")
      done
      if [ "$need_ghostty" -eq 1 ]; then
        ensure_ghosttykit || { setup_rc=$?; rm -rf "$ct_dir"; exit "$setup_rc"; }
      fi
      if [ "${#all_submodules[@]}" -gt 0 ]; then
        git submodule update --init --depth 1 -- "${all_submodules[@]}" || { setup_rc=$?; rm -rf "$ct_dir"; exit "$setup_rc"; }
      fi

      echo "compile-tests: building ${#par_indices[@]} independent Swift packages, $ct_jobs at a time${ct_per_job_budget:+ (CMUX_CI_CPU_BUDGET=$ct_per_job_budget each)}"
      local active_pids=() active_idxs=() next_pids=() next_idxs=() p_i pid done_idx rc
      for idx in "${par_indices[@]}"; do
        while [ "${#active_pids[@]}" -ge "$ct_jobs" ]; do
          next_pids=()
          next_idxs=()
          for ((p_i = 0; p_i < ${#active_pids[@]}; p_i++)); do
            pid="${active_pids[$p_i]}"
            done_idx="${active_idxs[$p_i]}"
            if kill -0 "$pid" 2>/dev/null; then
              next_pids+=("$pid")
              next_idxs+=("$done_idx")
            else
              rc=0
              wait "$pid" || rc=$?
              printf '%s\n' "$rc" > "$ct_dir/$done_idx.rc"
            fi
          done
          active_pids=(${next_pids[@]+"${next_pids[@]}"})
          active_idxs=(${next_idxs[@]+"${next_idxs[@]}"})
          [ "${#active_pids[@]}" -lt "$ct_jobs" ] || sleep 0.1
        done
        read -r -a words < <(printf '%s\n' "${plan_lines[$idx]}")
        (
          if [ -n "$ct_per_job_budget" ]; then
            export CMUX_CI_CPU_BUDGET="$ct_per_job_budget"
            source "$(dirname "$lane_script")/swift-test-debug-info.sh" || exit 2
          fi
          compile_tests_one_package "$ct_dir/$idx.rows" "$ct_dir/$idx.fail" 1 "${words[@]}"
        ) >"$ct_dir/$idx.out" 2>&1 &
        active_pids+=("$!")
        active_idxs+=("$idx")
      done
      for ((p_i = 0; p_i < ${#active_pids[@]}; p_i++)); do
        rc=0
        wait "${active_pids[$p_i]}" || rc=$?
        printf '%s\n' "$rc" > "$ct_dir/${active_idxs[$p_i]}.rc"
      done
      for idx in "${par_indices[@]}"; do
        [ ! -s "$ct_dir/$idx.out" ] || cat "$ct_dir/$idx.out"
        rc="$(cat "$ct_dir/$idx.rc" 2>/dev/null || echo 1)"
        if [ "$rc" -ne 0 ] && [ "$setup_rc" -eq 0 ]; then
          setup_rc="$rc"
        fi
      done
      if [ "$setup_rc" -ne 0 ]; then
        rm -rf "$ct_dir"
        exit "$setup_rc"
      fi
    fi
  fi

  # Assemble rows and failure counts in exact original plan order.
  local row_line pkg_f
  for ((idx = 0; idx < ${#plan_lines[@]}; idx++)); do
    if [ -f "$ct_dir/$idx.rows" ]; then
      while IFS= read -r row_line; do
        [ -n "$row_line" ] && rows+=("$row_line")
      done < "$ct_dir/$idx.rows"
    fi
    pkg_f="$(cat "$ct_dir/$idx.fail" 2>/dev/null || echo 0)"
    failed=$((failed + pkg_f))
  done
  rm -rf "$ct_dir"
  local table
  table="$(printf '%-34s %-30s %-10s %7s\n' package target result time; printf '%s\n' "${rows[@]}")"
  printf 'compile-tests results:\n%s\n' "$table"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '### Test target compile\n\n```\n%s\n```\n' "$table" >> "$GITHUB_STEP_SUMMARY"
  fi
  if [ "$failed" -ne 0 ]; then
    echo "compile-tests: a test target did not compile ($failed of ${#rows[@]})"
    exit 1
  fi
  echo "compile-tests: every planned test target compiled (${#rows[@]})"
}

# cmux NEXT's tests start acpmux daemons. A lane given no home of its own (a fleet step, `cmux-ci
# run`) gets one for this run, never the host's ~/.acpmux, and ends that home's daemons and agents
# and deletes it on exit (tests/test_ci_acpmux_job_home.py). An empty ACPMUX_SOCKET is unset.
end_own_acpmux_home() {
  local acpmux
  acpmux="$(PATH="$PATH:$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin" command -v acpmux || true)"
  [ -z "$acpmux" ] || env -u ACPMUX_SOCKET ACPMUX_HOME="$own_acpmux_home" "$acpmux" daemon shutdown --end-agents >/dev/null 2>&1 || true
  rm -rf "$own_acpmux_home"
}
case "$phase" in
  suite|packages|run)
    if [ -z "${ACPMUX_HOME:-}" ]; then
      own_acpmux_home="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/acpmux-home.XXXXXX")"
      export ACPMUX_HOME="$own_acpmux_home" ACPMUX_SOCKET=
      trap 'status=$?; end_own_acpmux_home; exit "$status"' EXIT
    fi
    ;;
esac

case "$phase" in
  suite)
    run_suite
    ;;
  compile-tests)
    run_compile_tests
    ;;
  prebuild-one)
    prebuild_one "$prebuild_package" "$prebuild_log"
    ;;
  ghostty-sha)
    resolve_ghostty_sha
    echo "${GHOSTTY_SHA:-}"
    ;;
  select)
    ensure_parent
    select_packages
    ;;
  packages)
    require_display_screen  # a display step asserts its screen in every phase that runs tests
    run_package_tests
    ;;
  run)
    ensure_parent
    # Under Actions the select step already wrote the outputs; this run only
    # needs the files.
    GITHUB_OUTPUT="" select_packages
    select_xcode
    require_display_screen
    interface_fingerprint
    if [ "$needs_ghosttykit" = true ]; then
      ensure_ghosttykit
    fi
    SELECTED_PACKAGES="$selected" SELECTED_COUNT="$count" run_package_tests
    ;;
esac
