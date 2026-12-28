#!/usr/bin/env bash
# Run a build-for-testing product's XCTest targets on a fleet pool phone (the fleet phone tool) instead of a simulator Mac.
#
# Input: a directory (CMUX_CI_PRODUCTS_DIR, or $1) holding ios-sim-build.tar.gz (Build/Products of
# `xcodebuild build-for-testing`, with its .xctestrun) and ios-sim-xctest-platform.tar.gz (the simulator platform's
# Developer frameworks), as zips from actions/upload-artifact or bare, and optionally ios-sim-repo-fixtures.tar.gz
# (the repo files the tests read, scripts/ci/ios-sim-repo-fixtures.txt: the phone has no checkout).
# Args: suite=NAME (labels the report), skip=TARGET (repeatable: a test target the run leaves out),
#       only=ID (repeatable: run just these, Target[/Class[/method]]), timeout=SECONDS (default 1800),
#       target_timeout=SECONDS (default 1500: one id's own limit when the run is sharded over phones, below).
#       effects=full|reduced (default full: the phones' motion and transparency, below).
# Output: artifacts/ios-sim-linux/result.tgz with junit.xml, summary.txt and the run's log; exit 0 only when every
# test that ran passed.
# bash32-parse: skip (the build fleet's Linux simulator pool runs it (--os linux); mapfile)
set -euo pipefail

products="${CMUX_CI_PRODUCTS_DIR:-}"
suite="kit"
timeout=1800
# 1500, not 900: run 46210095237 cut CmuxMobileLiveTests (591 tests done, 902 s) and CmuxMobileTerminalTests (379
# done, 904 s) at 900 s while still passing tests, so their Swift Testing half never ran. They start first (longest-first
# queue), so 1500 s keeps the run inside its 1800 s timeout and the step's 2400 s claim.
target_timeout=1500
effects="${SIMSDK_EFFECTS:-full}"
skips=()
onlys=()
for arg in "$@"; do
  case "$arg" in
    suite=*) suite="${arg#suite=}" ;;
    skip=*) skips+=("${arg#skip=}") ;;
    only=*) onlys+=("${arg#only=}") ;;
    timeout=*) timeout="${arg#timeout=}" ;;
    target_timeout=*) target_timeout="${arg#target_timeout=}" ;;
    effects=*) effects="${arg#effects=}" ;;
    *=*) echo "ios-sim-linux-test: unknown argument $arg" >&2; exit 2 ;;
    *) products="$arg" ;;
  esac
done
if [[ -z "$products" || ! -d "$products" ]]; then
  echo "ios-sim-linux-test: no products directory (CMUX_CI_PRODUCTS_DIR or the first argument)" >&2
  exit 2
fi

out="${CMUX_CI_ARTIFACT_DIR:-$PWD/artifacts/ios-sim-linux}"
work="$(mktemp -d "${RUNNER_TEMP:-/tmp}/ios-sim-linux.XXXXXX")"
mkdir -p "$out" "$work/build" "$work/plat"
log="$out/run.log"
: > "$log"

pack() {
  local rc=$?
  if command -v pigz >/dev/null 2>&1; then
    (tar -C "$out" --exclude result.tgz -cf - . | pigz -1 > "$work/result.tgz") 2>/dev/null && mv "$work/result.tgz" "$out/result.tgz" || true
  else
    GZIP=-1 tar -C "$out" --exclude result.tgz -czf "$work/result.tgz" . 2>/dev/null && mv "$work/result.tgz" "$out/result.tgz" || true
  fi
  exit "$rc"
}
trap pack EXIT

find_tarball() {
  local name="$1" optional="${2:-}" hit zip
  hit="$(find "$products" -name "$name.tar.gz" -print -quit)"
  if [[ -z "$hit" ]]; then
    zip="$(find "$products" -name "$name.zip" -print -quit)"
    if [[ -n "$zip" ]]; then
      mkdir -p "$work/zip/$name"
      unzip -oq "$zip" -d "$work/zip/$name"
      hit="$(find "$work/zip/$name" -name "$name.tar.gz" -print -quit)"
    fi
  fi
  if [[ -z "$hit" ]]; then
    [[ -n "$optional" ]] && return 0
    echo "ios-sim-linux-test: $name.tar.gz not found under $products" >&2
    exit 2
  fi
  echo "$hit"
}

unpack_tgz() {
  local archive="$1" dest="$2"
  if command -v pigz >/dev/null 2>&1; then
    pigz -dc "$archive" | tar -xf - -C "$dest"
  else
    tar -xzf "$archive" -C "$dest"
  fi
}
unpack_tgz "$(find_tarball ios-sim-build)" "$work/build"
unpack_tgz "$(find_tarball ios-sim-xctest-platform)" "$work/plat"
run="$(find "$work/build" -maxdepth 3 -name '*.xctestrun' | sort | head -1)"
if [[ -z "$run" ]]; then
  echo "ios-sim-linux-test: no .xctestrun in the build products" >&2
  exit 2
fi
# A Swift package's test targets are logic tests whose .xctestrun host is Xcode's xctest agent; the Linux simulator runner reads any
# TestHostPath as app-hosted and refuses the target, so drop that host and the runner runs them under its own xctest.
logic="${run%.xctestrun}.logic.xctestrun"
# The kit tests read repo files by their #filePath (seal vectors, schemas, Swift sources):
# the build path, which the simulator does not have. The repo
# fixtures unpack here and CMUX_REPO_ROOT (the phone sees the host's root at /Volumes/SystemRoot) points them there.
env_args=()
fixtures="$(find_tarball ios-sim-repo-fixtures optional)"
if [[ -n "$fixtures" ]]; then
  mkdir -p "$work/repo"
  unpack_tgz "$fixtures" "$work/repo"
  env_args=(--env "CMUX_REPO_ROOT=/Volumes/SystemRoot$work/repo")
  echo "ios-sim-linux-test: repo fixtures at $work/repo" | tee -a "$log"
else
  echo "ios-sim-linux-test: no ios-sim-repo-fixtures.tar.gz; tests that read repo files fail" | tee -a "$log"
fi
python3 -I "$(dirname "${BASH_SOURCE[0]}")/ios_sim_logic_xctestrun.py" "$run" "$logic" "${env_args[@]}" 2>&1 | tee -a "$log"
run="$logic"

# The fleet phone tool has -only-testing but no -skip-testing: a skip becomes the list of every other target in the xctestrun.
if [[ ${#onlys[@]} -eq 0 ]]; then
  mapfile -t onlys < <(python3 -I - "$run" "${skips[@]}" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    plist = plistlib.load(f)
skips = set(sys.argv[2:])
names = []
for config in plist.get("TestConfigurations", []):
    for target in config.get("TestTargets", []):
        names.append(target.get("BlueprintName", ""))
for key, value in plist.items():
    if isinstance(value, dict) and "TestBundlePath" in value:
        names.append(key)
for name in dict.fromkeys(names):
    if name and name not in skips:
        print(name)
PY
)
  if [[ ${#onlys[@]} -eq 0 ]]; then
    echo "ios-sim-linux-test: no test targets left in $run" >&2
    exit 2
  fi
fi

# The runner supplies the phone tool path (FLEET_PHONE_CLI) and its XCTest helper path.
phone="${FLEET_PHONE_CLI:?ios-sim-linux-test: FLEET_PHONE_CLI unset (not a fleet phone runner)}"
command -v "$phone" >/dev/null || { echo "ios-sim-linux-test: FLEET_PHONE_CLI=$phone is not on this host (not a linux-simsdk VM)" >&2; exit 2; }
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

# A UI test target (Target ending UITests, e.g. CmuxMobileAppUITests) needs the fleet phone tool's UI runner mode.
ui_args=()
# A pool phone is baked with Reduce Motion and Reduce Transparency on (cmuxterm-hq build-fleet/images/linux-simsdk:
# cheaper screens on lavapipe), and a Mac simulator runs with both off. The kit's motion tests read
# UIAccessibility.isReduceMotionEnabled and take the no-animation path, so they failed only here: run 46210095237's
# WorkspacesPullToRefreshTests "the slot closed in 1 frames" (ListPullToRefresh.move skips its slide under Reduce
# Motion), the AgentChat spring and the keyboard dock. So every phone runs with full effects, as the Mac does;
# effects=reduced keeps the bake's.
set_effects() {
  [[ "$effects" == full ]] || return 0
  local d
  for d in "$@"; do
    "$phone" --device "$d" effects full 2>&1 | tee -a "$log" \
      || echo "ios-sim-linux-test: could not set full effects on $d; its motion tests read Reduce Motion" | tee -a "$log"
  done
}
for id in "${onlys[@]}"; do [[ "${id%%/*}" == *UITests ]] && ui_args=(--ui); done

# Sharded: the runner may supply a shard tool (FLEET_PHONE_SHARD) that runs the ids over all its phones at once, one
# id at a time per phone, each with its own timeout, and merges their JUnit. Without it the kit's 17 targets ran one
# after another on one phone and one slow target spent the whole step: the simsdk run cmuxterm-hq 46062995718 took
# 719 s in CmuxMobileWorkspacesTests and was still in CmuxMobileLiveTests when its 2400 s claim ran out, so no kit run
# got a Linux verdict to compare with the Mac's. Each target is one id, so a slow target fails alone, with its log.
shard="${FLEET_PHONE_SHARD:-}"
phones="${SIMSDK_PHONES:-4}"
if [[ -n "$shard" && -f "$shard" && ${#onlys[@]} -gt 1 && "$phones" -gt 1 ]] 2>/dev/null; then
  [[ "$phones" -le ${#onlys[@]} ]] || phones=${#onlys[@]}
  (( target_timeout <= timeout )) || target_timeout=$timeout
  start=$(date +%s)
  "$phone" pool up "$phones" 2>&1 | tee -a "$log"
  mapfile -t devices < <(seq -f 'pool%g' 1 "$phones")
  set_effects "${devices[@]}"
  up=$(( $(date +%s) - start ))
  rc=0
  SIMSDK_SHARD_DIR="$out/shard" SIMSDK_HEARTBEAT_S="${SIMSDK_HEARTBEAT_S:-120}" \
    bash "$shard" --xctestrun "$run" --platform "$work/plat" --junit "$out/junit.xml" --timeout "$target_timeout" \
    --phones "$phones" "${ui_args[@]}" -- "${onlys[@]}" 2>&1 | tee -a "$log" || rc=${PIPESTATUS[0]}
  total=$(( $(date +%s) - start ))
else
start=$(date +%s)
"$phone" pool up 1 2>&1 | tee -a "$log"
set_effects pool1
up=$(( $(date +%s) - start ))

only_args=()
for id in "${onlys[@]}"; do only_args+=(--only-testing "$id"); done
rc=0
# pool up 1 makes the phone pool1 and the fleet phone tool's default device is p, so the run names pool1.
"$phone" -d pool1 test --xctestrun "$run" --platform "$work/plat" "${ui_args[@]}" "${only_args[@]}" \
  --junit "$out/junit.xml" --timeout "$timeout" 2>&1 | tee -a "$log" || rc=${PIPESTATUS[0]}
total=$(( $(date +%s) - start ))
fi

python3 -I - "$out/junit.xml" "$suite" "$rc" "$up" "$total" <<'PY' | tee "$out/summary.txt"
import sys, xml.etree.ElementTree as ET
path, suite, rc, up, total = sys.argv[1:]
counts = {"passed": 0, "failed": 0, "skipped": 0}
failed = []
try:
    root = ET.parse(path).getroot()
    for case in root.iter("testcase"):
        name = f'{case.get("classname", "")}/{case.get("name", "")}'
        if case.find("failure") is not None or case.find("error") is not None:
            counts["failed"] += 1
            failed.append(name)
        elif case.find("skipped") is not None:
            counts["skipped"] += 1
        else:
            counts["passed"] += 1
except (OSError, ET.ParseError) as e:
    print(f"no JUnit: {e}")
print(f"suite {suite}: exit {rc}, pool up {up} s, total {total} s, "
      f'passed {counts["passed"]}, failed {counts["failed"]}, skipped {counts["skipped"]}')
for name in failed:
    print("FAILED:", name)
PY
exit "$rc"
