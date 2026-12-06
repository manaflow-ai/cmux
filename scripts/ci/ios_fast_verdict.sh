#!/usr/bin/env bash
# The fast iOS verdict (pr-pipeline.yml's `ios-fast` job): build the iOS target(s) the diff changed and run only
# their tests, on the warm owned mini ios-fast-runner picked, before the full matrix reports. The plan is
# scripts/ci/ios_fast_verdict.py's (env PLAN, JSON): `tests` (kit test targets, run with -only-testing on one iPhone
# simulator), `build` (the kit's test bundle, built for testing, no run), `app` (xcodegen and the app for the
# simulator, no UI tests).
#
# Warm state, kept between runs on an owned Mac (the job checks out with clean: false):
#   - DerivedData and the resolved packages: the runner's per-stream slot (CMUX_DERIVED_DATA_SLOT, the glaeda disk
#     registry), the path the ios-kit step builds the kit in; its SourcePackages are the resolved SwiftPM checkouts,
#     so a warm slot skips the package update (-skipPackageUpdates) and reads only Package.resolved's versions.
#   - CmuxMobileLinkFFI.xcframework (gitignored): reused when its stamp names this tree's FFI key and the framework
#     was not rewritten since; else scripts/ci/ios_link_ffi.sh --simulator-only (the build fleet's full copy, or this
#     Mac builds the simulator slice alone: every test and build here is for the simulator).
#   - xcodegen: the pinned release cmux-next-ios-sim.sh uses, checksum-verified, in the runner's tool cache.
#
#   PLAN='{"tests":["CmuxMobileShellTests"],"build":false,"app":false}' bash scripts/ci/ios_fast_verdict.sh
#
# The app build on Linux (RFD 0051 route 9: compile-only checks off the Mac). CMUX_IOS_APP_BUILD_LINUX (pr-pipeline.yml,
# vars.CMUX_IOS_APP_BUILD_LINUX) picks the route when the plan builds the app and this Mac has the build fleet client:
#   shadow (unset): the Mac builds the app as before and is the verdict; the build fleet's Linux pool builds the same
#     commit for testing beside it (`cmux-ci ios-build --what sim-products`, the app, its extensions and the UI-test
#     runner cross-compiled for the arm64 simulator), and the step summary and the log's IOS_APP_BUILD_AGREEMENT line
#     record both sides, so the agreement count can be read before any cutover. It never changes the verdict.
#   on: the Linux pool's build is the app verdict (0 built, 1 a failed build) and this Mac skips its app build; with
#     no answer from the fleet the Mac builds it (a logged fallback), so a fleet fault is never a red.
#   off: the Mac only.
set -uo pipefail

tmp="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
GITHUB_WORKSPACE_ROOT="$(git rev-parse --show-toplevel)"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
plan="${PLAN:?PLAN is the plan JSON of scripts/ci/ios_fast_verdict.py}"
field() { python3 -I -c 'import json, sys; v = json.loads(sys.argv[1]).get(sys.argv[2]); print(" ".join(v) if isinstance(v, list) else ("1" if v else ""))' "$plan" "$1"; }
tests="$(field tests)"
build="$(field build)"
app="$(field app)"
started=$SECONDS
mac_app=""  # set when the Mac built the app: 0 built, 1 failed
phase() { printf -- '- %s: %s s\n' "$1" "$2" | tee -a "$summary"; }
printf '### iOS fast verdict\n\nplan: tests [%s], kit build %s, app build %s\n\n' "$tests" "${build:-no}" "${app:-no}" >> "$summary"

# --- the app on the build fleet's Linux pool (CMUX_IOS_APP_BUILD_LINUX) -------------------------------------------
linux_mode="${CMUX_IOS_APP_BUILD_LINUX:-shadow}"
case "$linux_mode" in on|shadow|off) ;; *) echo "::warning::CMUX_IOS_APP_BUILD_LINUX is on, shadow or off, not '$linux_mode'; shadow"; linux_mode=shadow ;; esac
linux_client="${CMUX_CI_CLIENT:-$HOME/.local/bin/cmux-ci}"
linux_dir="$tmp/ios-fast-linux-app"
linux_pid=""
linux_t0=$SECONDS
linux_start() {
  [[ -n "$app" && "$linux_mode" != off ]] || return 0
  local sha via
  sha="$(git rev-parse HEAD)"
  # A Mac off the tailnet (every Blacksmith Mac) has no client: there the job's own GitHub OIDC token submits the same
  # build to the controller's public route (scripts/ci/fleet_ios_build.py, same exit codes). The route builds only the
  # token's commit, so it is used only when that is the commit checked out here: a pull_request run checks out
  # github.sha, a dispatched verdict (ios-fast-verdict-dispatch.yml) a merge commit the token does not name.
  # Before this, 0 of 10 ios-fast runs from 05:20Z to 08:20Z on 2026-11-29 (all on Blacksmith Macs) recorded a shadow.
  if [[ -x "$linux_client" ]]; then
    via=client
  elif [[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" && "${GITHUB_SHA:-}" == "$sha" ]]; then
    via=oidc
  else
    if [[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ]]; then
      echo "app build on Linux: no build fleet client on ${RUNNER_NAME:-this Mac}, and this checkout ($sha) is not the token's commit (${GITHUB_SHA:-none}), so the public route cannot build it; the Mac builds it"
    else
      echo "app build on Linux: no build fleet client on ${RUNNER_NAME:-this Mac}; the Mac builds it"
    fi
    linux_mode=off
    return 0
  fi
  rm -rf "$linux_dir" && mkdir -p "$linux_dir"
  # Bounded inside the job's 40 min: 300 s for a Linux worker to claim it, 1200 s to build.
  if [[ "$via" == client ]]; then
    ( "$linux_client" ios-build --what sim-products --ref "$sha" --out "$linux_dir/out" \
        --timeout "${IOS_FAST_LINUX_TIMEOUT:-1200}" --queue-timeout "${IOS_FAST_LINUX_QUEUE_TIMEOUT:-300}" \
        > "$linux_dir/log" 2>&1
      echo "$?" > "$linux_dir/exit" ) &
  else
    ( python3 -I "${IOS_FAST_LINUX_PUBLIC:-$GITHUB_WORKSPACE_ROOT/scripts/ci/fleet_ios_build.py}" --what sim-products \
        --out "$linux_dir/out" --timeout "${IOS_FAST_LINUX_TIMEOUT:-1200}" \
        --queue-timeout "${IOS_FAST_LINUX_QUEUE_TIMEOUT:-300}" > "$linux_dir/log" 2>&1
      echo "$?" > "$linux_dir/exit" ) &
  fi
  linux_pid=$!
  if [[ "$via" == client ]]; then
    echo "app build on Linux ($linux_mode): build fleet ios-build sim-products at $sha"
  else
    echo "app build on Linux ($linux_mode): build fleet ios-build sim-products at $sha, by this job's OIDC token (no client on ${RUNNER_NAME:-this Mac})"
  fi
}
# Echoes the Linux leg's exit (0 built, 1 failed, else no answer, `wait` past the bound). Waits up to $1 s.
linux_collect() {
  local bound="$1" until=$((SECONDS + $1))
  [[ -n "$linux_pid" ]] || { echo none; return 0; }
  while [[ ! -f "$linux_dir/exit" ]] && (( SECONDS < until )) && kill -0 "$linux_pid" 2>/dev/null; do sleep 2; done
  if [[ -f "$linux_dir/exit" ]]; then
    wait "$linux_pid" 2>/dev/null
    cat "$linux_dir/exit"
  else
    echo wait
  fi
}
linux_stop() {
  [[ -n "$linux_pid" ]] && kill -0 "$linux_pid" 2>/dev/null && { pkill -P "$linux_pid" 2>/dev/null; kill "$linux_pid" 2>/dev/null; }
  rm -rf "$linux_dir/out"
  return 0
}
trap linux_stop EXIT
linux_start

# --- CmuxMobileLinkFFI.xcframework -------------------------------------------------------------------------------
# The kit tests need an iPhone simulator (scripts/ci/ios_sim_udid.py: the pinned runtime, else the newest). A Mac without one failed the kit at once, but the job still fetched
# the FFI and built the app cold until its 40 min limit cancelled it, a cancel, not a red (jobs 141164860816,
# 141182027021, 2026-11-29). With tests planned, the verdict fails here, in seconds, with the cause.
if [[ -n "$tests" ]] && ! python3 -I scripts/ci/ios_sim_udid.py >/dev/null; then
  echo "::error title=iOS fast verdict::no available iPhone simulator on ${RUNNER_NAME:-this Mac}; the kit tests ($tests) cannot run here"
  exit 1
fi

t=$SECONDS
xcf=cmux-next-ios/CmuxMobileKit/Frameworks/CmuxMobileLinkFFI.xcframework
stamp=cmux-next-ios/CmuxMobileKit/Frameworks/.ios-fast-verdict-ffi
mtime() { python3 -I -c 'import os, sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$1" 2>/dev/null; }
key="$(python3 -I scripts/ci/ios_link_ffi_key.py 2>/dev/null)" || key=""
if [[ -n "$key" && -f "$xcf/Info.plist" && -f "$stamp" && "$(cat "$stamp")" == "$key $(mtime "$xcf/Info.plist")" ]]; then
  echo "CmuxMobileLinkFFI.xcframework: this workspace's copy, same FFI inputs ($key)"
  ffi_how="reused"
else
  rm -f "$stamp"
  (cd cmux-next-ios/rust && rustup toolchain install "$(sed -n 's/^channel = "\(.*\)"$/\1/p' rust-toolchain.toml)" --profile minimal) || exit 1
  # The simulator slice is all this verdict runs: a Mac fallback skips the device slice and the host library build
  # (run 46454351608 built all four in 22 min and hit the job limit before its tests finished).
  bash scripts/ci/ios_link_ffi.sh 8 --simulator-only || exit 1
  # A Mac build rewrites the bindings, and they still typecheck when stale, so check them against the checked-in
  # copy here as ci/steps.toml's ios-kit steps do. Without this, a PR whose full ios job is skipped passes with stale
  # bindings and turns base red (cmux#62170: pane_filter_default checksum 6491 vs 37152, fixed by #64446).
  if ! git diff --exit-code -- cmux-next-ios/; then
    echo "::error title=iOS fast verdict::build-xcframework.sh changed tracked files (CmuxMobileLinkFFI.swift or Cargo.lock); run it and commit the result"
    exit 1
  fi
  # The fresh framework's new times made Xcode recompile every module importing it from the seeded DerivedData
  # (kit 169 warnings again, app 280-300 s). Where its bytes are the seed's, give it back the seed's times.
  if [[ -n "${CMUX_IOS_FAST_DD_ROOT:-}" && -f "$CMUX_IOS_FAST_DD_ROOT/link-ffi-files.json" ]]; then
    python3 -I scripts/ci/ios_link_ffi_pin.py replay "$xcf" "$CMUX_IOS_FAST_DD_ROOT/link-ffi-files.json" || true
  fi
  [[ -n "$key"&& -f "$xcf/Info.plist" ]] && printf '%s %s\n' "$key" "$(mtime "$xcf/Info.plist")" > "$stamp"
  ffi_how="fetched or built"
fi
phase "FFI ($ffi_how)" $((SECONDS - t))

status=0
# A hosted Mac has no slot: CMUX_IOS_FAST_DD_ROOT (pr-pipeline.yml, restored from ios-fast-verdict-seed.yml's warm
# DerivedData) holds the kit's (kit/) and the app's (app/) DerivedData; unset, both start empty under $tmp.
dd_root="${CMUX_IOS_FAST_DD_ROOT:-}"
if [[ -n "${CMUX_DERIVED_DATA_SLOT:-}" ]]; then
  dd="$CMUX_DERIVED_DATA_SLOT"
  app_dd="$CMUX_DERIVED_DATA_SLOT/dd"
elif [[ -n "$dd_root" ]]; then
  dd="$dd_root/kit"
  app_dd="$dd_root/app"
else
  dd="$tmp/dd-ios-sim"
  app_dd="$tmp/dd"
fi
packages=()
# A warm slot has the resolved checkouts: no network round trip for the package graph.
[[ -d "$dd/SourcePackages/checkouts" ]] && packages=(-skipPackageUpdates)
packages+=(-onlyUsePackageVersionsFromResolvedFile)

# The app's verdict: with CMUX_IOS_APP_BUILD_LINUX=on the Linux pool's build when it gave one, else this Mac's.
app_verdict() {
  local got
  if [[ "$linux_mode" == on && -n "$linux_pid" ]]; then
    got="$(linux_collect $(( ${IOS_FAST_LINUX_TIMEOUT:-1200} + ${IOS_FAST_LINUX_QUEUE_TIMEOUT:-300} + 120 )))"
    phase "app build on Linux (build fleet, exit $got)" $((SECONDS - linux_t0))
    case "$got" in
      0) echo "app build on Linux: built; this Mac skips its app build"; return 0 ;;
      1) echo "::error title=iOS fast verdict::the app or its UI tests did not build on Linux at $(git rev-parse HEAD)"
         grep -E "FAILED|error:|undefined symbol" "$linux_dir/log" | head -40
         return 1 ;;
      *) echo "::notice title=iOS fast verdict::no answer from the build fleet's Linux app build (exit $got); this Mac builds the app"
         tail -n 20 "$linux_dir/log" 2>/dev/null ;;
    esac
  fi
  app_build
}

# --- the kit: the changed targets' tests, or its test bundle built ------------------------------------------------
kit() {
  local t=$SECONDS status=0 built=0 udid bundle test_exit=0 failed_file failed_ids rerun_only id
  udid="$(python3 -I scripts/ci/ios_sim_udid.py)" || return 1
  bundle="$tmp/ios-fast.xcresult"
  rm -rf "$bundle"
  common=(-scheme CmuxMobileKit-Package -destination "id=$udid,arch=arm64" -enableCodeCoverage NO
    -derivedDataPath "$dd" "${packages[@]}" CODE_SIGNING_ALLOWED=NO -quiet)
  if [[ -n "$tests" ]]; then
    only=()
    for target in $tests; do only+=("-only-testing:$target"); done
    # The build runs first, outside the test bound: with the app building at once on a cold DerivedData the kit
    # build alone can pass 900 s, and a bound over build and tests killed a run that never started a test (cmux#59376,
    # run 46168068598: SWBBuildService still compiling at 900 s, "no test was in flight"). The job's ceiling bounds it.
    (cd cmux-next-ios/CmuxMobileKit && xcodebuild build-for-testing "${common[@]}" "${only[@]}") || status=1
    (( status )) || built=1
    phase "kit build for testing ($tests)" $((SECONDS - t))
    # A bound on the test run only: a hung test (no Swift Testing time limit) used to hold the verdict to the
    # job's 40 min ceiling. The stall window below catches a hang; the total is a backstop above the longest healthy
    # suite: CmuxMobileLiveTests runs about 1962 s on a 6-vCPU Mac (run 46154061623 finished, 1193 cases), so a
    # 900 s total killed every plan with it (cmux#65273 runs 46183201681, 46183241499 on two Macs). 2100 s fits
    # under the job's 40 min ceiling.
    # The test run is not -quiet: the watchdog names the hung test from the started/finished lines, and -quiet left
    # it only "Testing started" (cmux#59376, run 46185679058: 15 min, "no test was in flight"). With the lines, a
    # test that starts nothing new for --stall-seconds fails at once, named. The runner is launchd_sim's child, not
    # xcodebuild's, so --sample-also finds it for the stack sample.
    test_common=()
    for arg in "${common[@]}"; do [[ "$arg" == -quiet ]] || test_common+=("$arg"); done
    # Swift Testing starts every test of the plan at once in one runner: about 1190 CmuxMobileLiveTests on a 6-vCPU
    # hosted Mac, beside the app build. Over 700 took over 10 s and the wall-clock ones (time limits, deadlines,
    # waits) failed a different set each run (cmux#64037 jobs 141226850864, 141191977023; other PRs' jobs
    # 141224894123, 141220344838). The width is the cores, as package-test-lane.sh caps it; TEST_RUNNER_ carries it
    # to the simulator's test process. Guard: tests/test_ci_kit_test_width.py.
    width="${SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH:-$(sysctl -n hw.physicalcpu 2>/dev/null || echo 4)}"
    echo "Swift Testing width: $width"
    (( status )) || (cd cmux-next-ios/CmuxMobileKit && TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH="$width" python3 -I "$GITHUB_WORKSPACE_ROOT/scripts/ci/hung_test_watchdog.py" \
      --timeout-seconds "${IOS_FAST_TEST_TIMEOUT_SECONDS:-2100}" --stall-seconds "${IOS_FAST_TEST_STALL_SECONDS:-300}" \
      --sample-also 'iPhoneSimulator\.platform/.*xctest|CoreSimulator/Devices/'"$udid"'/.*\.xctest' \
      --label "iOS fast verdict kit tests ($tests)" -- \
      xcodebuild test-without-building "${test_common[@]}" "${only[@]}" -resultBundlePath "$bundle") || test_exit=$?
    (( test_exit )) && status=1
    # The counts and every failure, from the result bundle; the failed cases' -only-testing ids go to $failed_file.
    failed_file="$tmp/ios-fast-failed.txt"
    : > "$failed_file"
    xcrun xcresulttool get test-results tests --path "$bundle" --compact 2>/dev/null | python3 -I -c '
import json, sys
counts, failed = {}, []
def walk(node, path):
    if node.get("nodeType") == "Test Case":
        counts[node.get("result")] = counts.get(node.get("result"), 0) + 1
        if node.get("result") == "Failed":
            print("FAILED:", " / ".join(path))
            failed.append("/".join(path[1:]))
    for child in node.get("children", []):
        if child.get("nodeType") == "Failure Message":
            print("   ", child.get("name"))
        else:
            walk(child, path + [child.get("name", "")])
for root in json.load(sys.stdin).get("testNodes", []):
    walk(root, [root.get("name", "")])
print("iOS simulator test cases:", ", ".join(f"{k} {v}" for k, v in sorted(counts.items())))
if counts.get("Passed"):
    open(sys.argv[1], "w").write("".join(f"{t}\n" for t in failed))
' "$failed_file" | tee -a "$summary" || echo "::warning::could not read the result bundle"
    phase "kit tests ($tests)" $((SECONDS - t))
    # FLAKE_RERUN_ALONE: a timing test that failed among a full suite (a deadline, a wait, a snapshot taken before
    # the page drew) is run again by itself, once. Three different ones each failed one run that its rerun passed
    # (jobs 141377553514 TabCardPreviewTests, 141345074330 WorkspaceSyncKnownTests, 141321463145 a latency test,
    # 2026-11-29; NOW's false reds). Only a test failure: a hang or a timeout (the watchdog's 124, a signal's 128+)
    # stays red, and so do more than IOS_FAST_FLAKE_RERUN_MAX failed cases. A pass prints a warning naming each one,
    # so a flaky test stays visible; a second failure is the verdict.
    # A read loop, not mapfile: the Macs run /bin/bash 3.2, which has no mapfile, and under set -u the array it never
    # filled crashed the verdict after real failures ("mapfile: command not found", then "failed_ids: unbound
    # variable", cmux#70817 run 46566464554), hiding which tests failed.
    failed_ids=()
    if [[ -s "$failed_file" ]]; then
      while IFS= read -r id || [[ -n "$id" ]]; do [[ -n "$id" ]] && failed_ids+=("$id"); done < "$failed_file"
    fi
    if (( test_exit > 0 && test_exit < 124 )) && (( ${#failed_ids[@]} >= 1 &&
      ${#failed_ids[@]} <= ${IOS_FAST_FLAKE_RERUN_MAX:-3} )); then
      rerun_only=()
      for id in "${failed_ids[@]}"; do rerun_only+=("-only-testing:$id"); done
      echo "iOS fast verdict: rerunning ${#failed_ids[@]} failed case(s) alone: ${failed_ids[*]}"
      rm -rf "$tmp/ios-fast-rerun.xcresult"
      t=$SECONDS
      if (cd cmux-next-ios/CmuxMobileKit && TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH="$width" python3 -I "$GITHUB_WORKSPACE_ROOT/scripts/ci/hung_test_watchdog.py" \
        --timeout-seconds 600 --stall-seconds "${IOS_FAST_TEST_STALL_SECONDS:-300}" \
        --label "iOS fast verdict kit rerun (${failed_ids[*]})" -- \
        xcodebuild test-without-building "${test_common[@]}" "${rerun_only[@]}" -resultBundlePath "$tmp/ios-fast-rerun.xcresult"); then
        for id in "${failed_ids[@]}"; do
          echo "::warning title=iOS fast verdict::$id failed beside the suite, then passed run alone: a flaky test (timing); fix it"
        done
        echo "Flaky (passed alone on rerun): ${failed_ids[*]}" >> "$summary"
        status=0
      fi
      phase "kit rerun of the failed cases" $((SECONDS - t))
    fi
    # The tests that read the main thread's CPU time (CMUX_KIT_MEASURED_ALONE) run after the rest, alone, when the plan
    # selects them: beside the other @MainActor suites their frames measured those suites' work too (T43). The same
    # products; none selected is a pass with one line. A built kit only: a failed build ran no test.
    if (( built )); then
      t=$SECONDS
      (cd cmux-next-ios/CmuxMobileKit && python3 -I "$GITHUB_WORKSPACE_ROOT/scripts/ci/ios_kit_measured_alone.py" run \
        --result "$tmp/ios-fast-measured.xcresult" --timeout 600 --summary "$summary" "${only[@]}" -- \
        xcodebuild test-without-building "${common[@]}") || status=1
      phase "kit tests measured alone" $((SECONDS - t))
    fi
  else
    (cd cmux-next-ios/CmuxMobileKit && xcodebuild build-for-testing "${common[@]}") || status=1
    phase "kit build for testing" $((SECONDS - t))
  fi
  return "$status"
}

# --- the app: xcodegen, then the simulator build (cmux-next-ios-sim.sh's build command, no install or launch) -------
app_build() {
  local t=$SECONDS status=0 part got
  xcodegen_version=2.46.0
  xcodegen_sha256=4d9e34b62172d645eed6457cac13fc222569974098ef4ee9c3368bedf0196806
  tools="${RUNNER_TOOL_CACHE:-$tmp}/xcodegen-$xcodegen_version"
  xcodegen="$tools/xcodegen/bin/xcodegen"
  if [[ ! -x "$xcodegen" ]]; then
    part="$(mktemp -d "$tmp/xcodegen.XXXXXX")"
    curl -fsSL --retry 3 --retry-delay 2 -o "$part/xcodegen.zip" \
      "https://github.com/yonaskolb/XcodeGen/releases/download/$xcodegen_version/xcodegen.zip" ||
      { echo "::error::could not download xcodegen $xcodegen_version"; return 1; }
    got="$(shasum -a 256 "$part/xcodegen.zip" | awk '{ print $1 }')"
    [[ "$got" == "$xcodegen_sha256" ]] || { echo "::error::xcodegen zip sha256 $got, expected $xcodegen_sha256"; return 1; }
    unzip -q "$part/xcodegen.zip" -d "$part" && mkdir -p "$(dirname "$tools")" && rm -rf "$tools" && mv "$part" "$tools"
  fi
  (cd cmux-next-ios && "$xcodegen" generate -q) || { echo "::error::xcodegen failed"; return 1; }
  xcodebuild -project cmux-next-ios/CmuxMobileApp.xcodeproj -scheme CmuxMobileApp -configuration Demo \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$app_dd" "${packages[@]}" \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= ARCHS=arm64 ONLY_ACTIVE_ARCH=YES -quiet \
    'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG CMUX_MOBILE_DEMO' build-for-testing || status=1
  # build-for-testing: the scheme's test target CmuxMobileAppUITests compiles too (cmux#55664 broke only it).
  phase "app build-for-testing (CmuxMobileApp + CmuxMobileAppUITests, iOS Simulator)" $((SECONDS - t))
  mac_app="$status"
  return "$status"
}

# The kit and the app build in their own DerivedData (the slot, the slot's dd), so with both planned they run at
# once: the verdict waits for the longer one, not their sum (run 46009436922: kit 144 s then app 215 s, 359 s
# serial). Neither build saturates the Mac for its whole length (module chains, links, the test run on one simulator).
if [[ -n "$tests" || -n "$build" ]] && [[ -n "$app" ]]; then
  t=$SECONDS
  kit & kit_pid=$!
  app_verdict || status=1
  wait "$kit_pid" || status=1
  phase "kit and app, at once" $((SECONDS - t))
elif [[ -n "$tests" || -n "$build" ]]; then
  kit || status=1
elif [[ -n "$app" ]]; then
  app_verdict || status=1
fi

# Shadow: the Mac's app verdict stands; the Linux side is recorded beside it, waiting up to 60 s more for it, so the shadow never holds the verdict long.
if [[ "$linux_mode" == shadow && -n "$linux_pid" ]]; then
  linux_exit="$(linux_collect "${IOS_FAST_LINUX_SHADOW_WAIT:-60}")"
  linux_seconds=$((SECONDS - linux_t0))
  case "$linux_exit" in 0) linux_verdict=pass ;; 1) linux_verdict=fail ;; *) linux_verdict="none" ;; esac
  case "$mac_app" in 0) mac_verdict=pass ;; 1) mac_verdict=fail ;; *) mac_verdict=none ;; esac
  agree=none
  [[ "$linux_verdict" != none && "$mac_verdict" != none ]] && { [[ "$linux_verdict" == "$mac_verdict" ]] && agree=yes || agree=no; }
  printf '\n**iOS app build, Linux shadow:** Linux %s (exit %s) in %s s, this Mac %s; agree %s\n' \
    "$linux_verdict" "$linux_exit" "$linux_seconds" "$mac_verdict" "$agree" >> "$summary"
  # One line the agreement count reads from the job log (RFD 0051 route 9 cutover).
  printf 'IOS_APP_BUILD_AGREEMENT {"sha":"%s","linux":"%s","linux_exit":"%s","linux_seconds":%s,"mac":"%s","agree":"%s"}\n' \
    "$(git rev-parse HEAD)" "$linux_verdict" "$linux_exit" "$linux_seconds" "$mac_verdict" "$agree"
  if [[ "$linux_verdict" == fail ]]; then
    echo "app build on Linux (shadow) failed; first errors:"
    grep -E "FAILED|error:|undefined symbol" "$linux_dir/log" | head -20
  fi
fi

phase "fast verdict total" $((SECONDS - started))
(( status )) && echo "::error title=iOS fast verdict::the changed iOS target failed; the full matrix (ios job, kit and phone cells after merge) still runs"
exit "$status"
