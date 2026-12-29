#!/usr/bin/env bash
# Exercise the xcodebuild diagnostic wrapper with deterministic fake commands.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WRAPPER="$ROOT_DIR/scripts/ci/run-xcodebuild-with-diagnostics.sh"
RELOAD="$ROOT_DIR/scripts/reload.sh"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
# The wrapper keeps a failed build's output under TMPDIR when RUNNER_TEMP is unset.
export TMPDIR="$TMP_DIR"
unset RUNNER_TEMP

cat >"$TMP_DIR/fake-xcodebuild.sh" <<'EOF'
#!/usr/bin/env bash
printf 'fake xcodebuild args: %s\n' "$*"
if [[ -n "${FAKE_XCODEBUILD_ERRORS:-}" ]]; then
  if [[ -n "${FAKE_XCODEBUILD_MANY_ERRORS:-}" ]]; then
    for i in {1..60}; do echo "/src/App/Thing$i.swift:21:42: error: synthetic failure $i"; done
  else
    echo "/src/App/Thing.swift:21:42: error: generic parameter 'T' could not be inferred"
    echo "   |   \`- error: generic parameter 'T' could not be inferred"
    echo "<unknown>:0: error: deinit is marked isolated, but containing class 'TerminalSession' is not isolated to an actor"
  fi
  for _ in {1..200}; do echo "noise line"; done
  echo "/src/App/Thing.swift:21:42: error: generic parameter 'T' could not be inferred"
  echo "** BUILD FAILED **"
  echo "The following build commands failed:"
  echo "	SwiftCompile normal arm64 Thing.swift (in target 'App' from project 'App')"
  echo "(1 failure)"
fi
if [[ -n "${FAKE_XCODEBUILD_PHASE_FAIL:-}" ]]; then
  # An earlier run of the same Embed CEF header (an incremental retry): only the
  # last block under a repeated header is its failure.
  echo "PhaseScriptExecution Embed\\ CEF /build/Script-2.sh (in target 'App' from project 'App')"
  echo "stale-cef-attempt"
  echo ""
  echo "PhaseScriptExecution Bundle\\ acpmux /build/Script-1.sh (in target 'App' from project 'App')"
  echo "    cd /src"
  echo "    export ACTION\\=build"
  echo "bundled acpmux"
  echo ""
  echo "CpResource /build/a.txt /src/a.txt (in target 'App' from project 'App')"
  echo "    builtin-copy /src/a.txt /build"
  echo ""
  echo "PhaseScriptExecution Embed\\ CEF /build/Script-2.sh (in target 'App' from project 'App')"
  echo "    cd /src"
  for i in {1..50}; do echo "    export VAR_$i\\=x"; done
  echo "    /bin/sh -c /build/Script-2.sh"
  for i in {1..35}; do echo "cef-line-$i"; done
  echo "cmux Helper (Renderer).app: replacing existing signature"
  echo ""
  # Another phase between the failed phase and its failure line: the report
  # must still pin the failure on Embed CEF, from the failed-commands list.
  echo "PhaseScriptExecution Copy\\ licenses /build/Script-4.sh (in target 'App' from project 'App')"
  echo "    cd /src"
  echo "licenses copied"
  echo "Command PhaseScriptExecution failed with a nonzero exit code"
  echo ""
  echo "PhaseScriptExecution Bundle\\ cmux-tui /build/Script-3.sh (in target 'App' from project 'App')"
  echo "    cd /src"
  echo "tui: missing tree"
  echo "Command PhaseScriptExecution failed with a nonzero exit code"
  echo ""
  echo "** BUILD FAILED **"
  echo "The following build commands failed:"
  echo "	PhaseScriptExecution Embed\\ CEF /build/Script-2.sh (in target 'App' from project 'App')"
  echo "	PhaseScriptExecution Bundle\\ cmux-tui /build/Script-3.sh (in target 'App' from project 'App')"
  echo "(2 failures)"
fi
if [[ -n "${FAKE_XCODEBUILD_DELAY:-}" ]]; then
  python3 -c 'import os, time; time.sleep(float(os.environ["FAKE_XCODEBUILD_DELAY"]))'
fi
exit "${FAKE_XCODEBUILD_STATUS:-0}"
EOF
chmod +x "$TMP_DIR/fake-xcodebuild.sh"

# reload.sh must route CI builds through the diagnostics wrapper (the media tour
# calls reload.sh directly), while a local reload keeps invoking xcodebuild.
set_xcodebuild_command_body="$(sed -n '/^set_xcodebuild_command() {/,/^}/p' "$RELOAD")"
reload_is_measurement_step() { return 1; }
reload_derived_data_is_warm_slot() { return 1; }
SCRIPT_DIR="$ROOT_DIR/scripts"
DERIVED_DATA="$TMP_DIR/derived"
RELOAD_LOG="$TMP_DIR/reload.log"
CI=1
GITHUB_ACTIONS=""
eval "$set_xcodebuild_command_body"
set_xcodebuild_command
if [[ "${XCODEBUILD_COMMAND[*]}" != "$ROOT_DIR/scripts/ci/run-xcodebuild-with-diagnostics.sh -- xcodebuild" ]]; then
  echo "FAIL: CI reload must use the xcodebuild diagnostics wrapper" >&2
  printf 'command: %q\n' "${XCODEBUILD_COMMAND[@]}" >&2
  exit 1
fi
CI=""
eval "$set_xcodebuild_command_body"
set_xcodebuild_command
if [[ "${XCODEBUILD_COMMAND[*]}" != "xcodebuild" ]]; then
  echo "FAIL: local reload must keep using raw xcodebuild" >&2
  printf 'command: %q\n' "${XCODEBUILD_COMMAND[@]}" >&2
  exit 1
fi
reload_is_measurement_step() { return 0; }
measurement_derived_data_path() { printf '%s\n' "$DERIVED_DATA"; }
CI=1
eval "$set_xcodebuild_command_body"
set_xcodebuild_command
expected_measurement=(
  "$ROOT_DIR/scripts/cmux-next/stale-module-second-build.sh"
  "$DERIVED_DATA"
  "$RELOAD_LOG"
  "$ROOT_DIR/scripts/ci/run-xcodebuild-with-diagnostics.sh"
  --
  xcodebuild
)
if [[ "${XCODEBUILD_COMMAND[*]}" != "${expected_measurement[*]}" ]]; then
  echo "FAIL: measurement reload must retain stale-module retry around diagnostics wrapper" >&2
  printf 'command: %q\n' "${XCODEBUILD_COMMAND[@]}" >&2
  exit 1
fi

if ! "$WRAPPER" -- "$TMP_DIR/fake-xcodebuild.sh" -scheme cmux >"$TMP_DIR/success.log" 2>&1; then
  echo "FAIL: wrapper must preserve a successful xcodebuild exit" >&2
  exit 1
fi
grep -Fq 'xcodebuild exit status: 0' "$TMP_DIR/success.log"
grep -Fq 'fake xcodebuild args: -scheme cmux' "$TMP_DIR/success.log"

set +e
FAKE_XCODEBUILD_STATUS=137 "$WRAPPER" -- "$TMP_DIR/fake-xcodebuild.sh" -scheme cmux >"$TMP_DIR/failure.log" 2>&1
status=$?
set -e
if [[ "$status" -ne 137 ]]; then
  echo "FAIL: wrapper must return the xcodebuild status, got $status" >&2
  exit 1
fi
grep -Fq 'xcodebuild exit status: 137' "$TMP_DIR/failure.log"
grep -Fq 'xcodebuild termination: signal=9' "$TMP_DIR/failure.log"
grep -Fq 'resource diagnostics follow' "$TMP_DIR/failure.log"
grep -Fq -- '--- top processes by resident memory ---' "$TMP_DIR/failure.log"

set +e
FAKE_XCODEBUILD_ERRORS=1 FAKE_XCODEBUILD_STATUS=65 \
  "$WRAPPER" -- "$TMP_DIR/fake-xcodebuild.sh" -scheme cmux >"$TMP_DIR/errors.log" 2>&1
status=$?
set -e
if [[ "$status" -ne 65 ]]; then
  echo "FAIL: wrapper must return xcodebuild's exit 65, got $status" >&2
  exit 1
fi
# Each distinct error becomes one annotation, with file and line when present.
if [[ "$(grep -c '^::error file=/src/App/Thing.swift,line=21,col=42::generic parameter' "$TMP_DIR/errors.log")" -ne 1 ]]; then
  echo "FAIL: a located compiler error must become exactly one file annotation" >&2
  cat "$TMP_DIR/errors.log" >&2
  exit 1
fi
grep -Fq "::error::<unknown>:0: error: deinit is marked isolated" "$TMP_DIR/errors.log"
set +e
FAKE_XCODEBUILD_ERRORS=1 FAKE_XCODEBUILD_MANY_ERRORS=1 FAKE_XCODEBUILD_STATUS=65 \
  "$WRAPPER" -- "$TMP_DIR/fake-xcodebuild.sh" -scheme cmux >"$TMP_DIR/many-errors.log" 2>&1
status=$?
set -e
if [[ "$status" -ne 65 ]]; then
  echo "FAIL: many-error fixture must preserve xcodebuild's exit 65, got $status" >&2
  exit 1
fi
grep -Fq -- '--- first 50 xcodebuild error lines' "$TMP_DIR/many-errors.log"
first_error_section_count="$(awk '
  /--- first 50 xcodebuild error lines/ { section++; next }
  section == 1 && /^--- / { exit }
  section == 1 && /^\/src\/App\/Thing[0-9][0-9]*\.swift:21:42: error: synthetic failure/ { count++ }
  END { print count + 0 }
' "$TMP_DIR/many-errors.log")"
if [[ "$first_error_section_count" -ne 50 ]]; then
  echo "FAIL: the wrapper must print the first 50 distinct error lines" >&2
  exit 1
fi
if grep -q '^::error.*`- error' "$TMP_DIR/errors.log"; then
  echo "FAIL: the pretty-printed diagnostic gutter must not become an annotation" >&2
  exit 1
fi
# The log ends with the errors, after the resource diagnostics.
tail -n 12 "$TMP_DIR/errors.log" | grep -Fq "<unknown>:0: error: deinit is marked isolated"
tail -n 12 "$TMP_DIR/errors.log" | grep -Fq "The following build commands failed:"
grep -Fq 'noise line' "$TMP_DIR/errors.log"

for invalid_interval in 0 0.0 00; do
  if CMUX_XCODEBUILD_HEARTBEAT_SECONDS="$invalid_interval" \
    "$WRAPPER" -- "$TMP_DIR/fake-xcodebuild.sh" -scheme cmux >"$TMP_DIR/invalid.log" 2>&1; then
    echo "FAIL: heartbeat interval $invalid_interval must be rejected" >&2
    exit 1
  fi
done

: >"$TMP_DIR/heartbeat.log"
FAKE_XCODEBUILD_DELAY=0.3 \
  CMUX_XCODEBUILD_HEARTBEAT_SECONDS=0.05 \
  "$WRAPPER" -- "$TMP_DIR/fake-xcodebuild.sh" -scheme cmux >"$TMP_DIR/heartbeat.log" 2>&1 &
wrapper_pid=$!
for _ in {1..500}; do
  if grep -Fq 'xcodebuild heartbeat:' "$TMP_DIR/heartbeat.log"; then
    break
  fi
  sleep 0.02
done
if ! grep -Fq 'xcodebuild heartbeat:' "$TMP_DIR/heartbeat.log"; then
  kill "$wrapper_pid" 2>/dev/null || true
  wait "$wrapper_pid" 2>/dev/null || true
  echo "FAIL: wrapper must emit a heartbeat while xcodebuild is quiet" >&2
  exit 1
fi
if ! wait "$wrapper_pid"; then
  echo "FAIL: heartbeat test command should complete successfully" >&2
  exit 1
fi

cat >"$TMP_DIR/fake-descendant.sh" <<'EOF'
#!/usr/bin/env bash
descendant_marker="${FAKE_DESCENDANT_MARKER:?}"
(
  trap '' INT TERM
  while :; do sleep 1; done
) &
printf '%s\n' "$!" >"$descendant_marker"
trap 'exit 0' INT TERM
while :; do sleep 1; done
EOF
chmod +x "$TMP_DIR/fake-descendant.sh"
: >"$TMP_DIR/descendant.log"
FAKE_DESCENDANT_MARKER="$TMP_DIR/descendant.pid" \
  CMUX_XCODEBUILD_HEARTBEAT_SECONDS=0.05 \
  "$WRAPPER" -- "$TMP_DIR/fake-descendant.sh" >"$TMP_DIR/descendant.log" 2>&1 &
wrapper_pid=$!
for _ in {1..500}; do
  if [[ -s "$TMP_DIR/descendant.pid" ]]; then
    break
  fi
  sleep 0.02
done
if [[ ! -s "$TMP_DIR/descendant.pid" ]]; then
  kill -TERM "$wrapper_pid" 2>/dev/null || true
  wait "$wrapper_pid" 2>/dev/null || true
  echo "FAIL: cancellation fixture did not start its descendant" >&2
  exit 1
fi
descendant_pid="$(cat "$TMP_DIR/descendant.pid")"
kill -TERM "$wrapper_pid"
wait "$wrapper_pid" 2>/dev/null || true
if kill -0 "$descendant_pid" 2>/dev/null \
  && ! ps -p "$descendant_pid" -o state= 2>/dev/null | grep -q 'Z'; then
  kill -KILL "$descendant_pid" 2>/dev/null || true
  echo "FAIL: cancellation must reap descendants that ignore SIGTERM" >&2
  exit 1
fi

set +e
FAKE_XCODEBUILD_PHASE_FAIL=1 FAKE_XCODEBUILD_STATUS=65 \
  "$WRAPPER" -- "$TMP_DIR/fake-xcodebuild.sh" -scheme cmux >"$TMP_DIR/phase.log" 2>&1
status=$?
set -e
if [[ "$status" -ne 65 ]]; then
  echo "FAIL: phase-failure fixture must preserve xcodebuild's exit 65, got $status" >&2
  exit 1
fi
# One section per failed phase: header line through its annotation.
phase_report() {
  # ENVIRON, not -v: awk -v reads escapes, so gawk and BSD awk turn the "\ " of
  # an escaped phase name into a plain space.
  WANT="$1" awk '/^--- failed run script phase:/ { show = index($0, ENVIRON["WANT"]) > 0 } show { print } /^::error::run script phase failed:/ { show = 0 }' "$TMP_DIR/phase.log"
}
cef_section="$(phase_report 'Embed\ CEF')"
tui_section="$(phase_report 'Bundle\ cmux-tui')"
grep -Fxq 'cef-line-35' <<<"$cef_section"
grep -Fxq 'cef-line-7' <<<"$cef_section"
grep -Fxq 'cmux Helper (Renderer).app: replacing existing signature' <<<"$cef_section"
grep -Fxq '::error::run script phase failed: Embed CEF' <<<"$cef_section"
if grep -Eq '^cef-line-6$|export VAR_|bundled acpmux|builtin-copy|/bin/sh -c|stale-cef-attempt' <<<"$cef_section"; then
  echo "FAIL: a failed phase report holds only that phase's last 30 output lines" >&2
  exit 1
fi
grep -Fxq 'tui: missing tree' <<<"$tui_section"
grep -Fxq '::error::run script phase failed: Bundle cmux-tui' <<<"$tui_section"
if grep -Fq 'licenses copied' <<<"$cef_section" || grep -Fq 'Copy\ licenses' "$TMP_DIR/phase.log" \
  && grep -Fq -- '--- failed run script phase: PhaseScriptExecution Copy' "$TMP_DIR/phase.log"; then
  echo "FAIL: a phase that did not fail never gets a failure report or another phase's lines" >&2
  exit 1
fi
if grep -Fq 'cef-line' <<<"$tui_section"; then
  echo "FAIL: each failed phase reports only its own output" >&2
  exit 1
fi

# A build that stops (no output, no new process, no CPU) is ended with status 124,
# as run 43673773157's deadlocked build service should have been, instead of
# heartbeating until the job's timeout. Without the watchdog this fixture sleeps
# 120 seconds and exits 0. The bound below (60 s) sits well under that sleep and
# well over the 2 s window, so a loaded land-gates host (22 s at 8b598f94da0c,
# #78606) still passes while a missing watchdog still fails.
cat >"$TMP_DIR/fake-stalled.sh" <<'EOF'
#!/usr/bin/env bash
echo "SwiftDriver MessagesLabHome normal arm64 (in target 'MessagesLabHome' from project 'CmuxMessagesLab')"
python3 -c 'import time; time.sleep(120)'
echo "fake stalled build finished"
EOF
chmod +x "$TMP_DIR/fake-stalled.sh"
stall_started="$(date '+%s')"
set +e
CMUX_XCODEBUILD_HEARTBEAT_SECONDS=0.1 CMUX_XCODEBUILD_STALL_SECONDS=2 \
  "$WRAPPER" -- "$TMP_DIR/fake-stalled.sh" >"$TMP_DIR/stalled.log" 2>&1
status=$?
set -e
stall_took=$(( $(date '+%s') - stall_started ))
if [[ "$status" -ne 124 ]]; then
  echo "FAIL: a stalled build must end with status 124, got $status after ${stall_took}s" >&2
  cat "$TMP_DIR/stalled.log" >&2
  exit 1
fi
if [[ "$stall_took" -ge 60 ]]; then
  echo "FAIL: the stalled build must end soon after its stall window, took ${stall_took}s" >&2
  exit 1
fi
grep -Fq '::error::xcodebuild stalled: no output' "$TMP_DIR/stalled.log"
grep -Fq 'xcodebuild termination: stalled' "$TMP_DIR/stalled.log"
grep -Fq -- '--- stalled build process tree ---' "$TMP_DIR/stalled.log"
if grep -Fq 'fake stalled build finished' "$TMP_DIR/stalled.log"; then
  echo "FAIL: the stalled build's process tree must be ended" >&2
  exit 1
fi

# A silent build that is still using CPU (one long Swift-driver step) is not
# stalled, however long its silence.
# Why 4 s and 0.05 s CPU: build_tree_snapshot reads /proc/<pid>/stat ticks (10 ms resolution) on Linux and fractional
# ps CPU time on macOS, while the idle clock counts whole epoch seconds so a 4 s window can close in ~3.01 s of wall
# time. Under parallel shell-guards-reading-changes load on Blacksmith runners (8-10x CPU oversubscription; PR #91168
# runs 52592973214 and 52603944767), each runnable Python worker gets ~10-12% of a core (~0.35-0.45 s CPU in 3-4 s),
# tripping a 0.5 s threshold. 0.05 s (5 Linux clock ticks) stays strictly above an idle/stalled tree (0.00 s) while
# needing under 2% of a core so a genuinely busy silent build never false-stalls under heavy contention.
cat >"$TMP_DIR/fake-busy-silent.sh" <<'EOF'
#!/usr/bin/env bash
python3 -c '
import time
end = time.time() + 7
while time.time() < end:
    pass
'
echo "fake busy build finished"
EOF
chmod +x "$TMP_DIR/fake-busy-silent.sh"
set +e
CMUX_XCODEBUILD_HEARTBEAT_SECONDS=0.1 CMUX_XCODEBUILD_STALL_SECONDS=4 CMUX_XCODEBUILD_STALL_CPU_SECONDS=0.05 \
  "$WRAPPER" -- "$TMP_DIR/fake-busy-silent.sh" >"$TMP_DIR/busy-silent.log" 2>&1
status=$?
set -e
if [[ "$status" -ne 0 ]] || ! grep -Fq 'fake busy build finished' "$TMP_DIR/busy-silent.log"; then
  echo "FAIL: a silent build that uses CPU must run to the end, got $status" >&2
  cat "$TMP_DIR/busy-silent.log" >&2
  exit 1
fi
if grep -Fq 'xcodebuild stalled' "$TMP_DIR/busy-silent.log"; then
  echo "FAIL: a build using CPU must never be called stalled" >&2
  exit 1
fi

# A build service crash ("The Xcode build system has crashed. Build again to continue.") builds once more, once.
# The fake counts its runs in a file; FAKE_CRASH_TIMES says how many of them crash.
cat >"$TMP_DIR/fake-service-crash.sh" <<'EOF'
#!/usr/bin/env bash
count_file="$FAKE_CRASH_COUNT_FILE"
runs=$(( $(cat "$count_file" 2>/dev/null || echo 0) + 1 ))
echo "$runs" >"$count_file"
echo "fake build run $runs"
if (( runs <= FAKE_CRASH_TIMES )); then
  echo "error: unexpected service error: The Xcode build system has crashed. Build again to continue."
  echo "** BUILD FAILED **"
  exit 65
fi
echo "** BUILD SUCCEEDED **"
EOF
chmod +x "$TMP_DIR/fake-service-crash.sh"
# Baseline: the media path used to invoke xcodebuild directly, so one service
# crash failed the build after its first attempt.
set +e
FAKE_CRASH_COUNT_FILE="$TMP_DIR/crash-raw.count" FAKE_CRASH_TIMES=1 \
  "$TMP_DIR/fake-service-crash.sh" >"$TMP_DIR/crash-raw.log" 2>&1
raw_status=$?
set -e
if [[ "$raw_status" -ne 65 || "$(cat "$TMP_DIR/crash-raw.count")" != 1 ]]; then
  echo "FAIL: the raw xcodebuild baseline must fail after one service-crash attempt" >&2
  cat "$TMP_DIR/crash-raw.log" >&2
  exit 1
fi
set +e
FAKE_CRASH_COUNT_FILE="$TMP_DIR/crash-once.count" FAKE_CRASH_TIMES=1 \
  "$WRAPPER" -- "$TMP_DIR/fake-service-crash.sh" >"$TMP_DIR/crash-once.log" 2>&1
status=$?
set -e
if [[ "$status" -ne 0 || "$(cat "$TMP_DIR/crash-once.count")" != 2 ]] \
  || ! grep -q '^::warning::xcodebuild: the Xcode build service crashed' "$TMP_DIR/crash-once.log"; then
  echo "FAIL: a build service crash must build once more and pass, got status $status" >&2
  cat "$TMP_DIR/crash-once.log" >&2
  exit 1
fi
echo "metric: raw xcodebuild crash fixture = 1 attempt, exit 65; diagnostics wrapper = 2 attempts, exit 0"
set +e
FAKE_CRASH_COUNT_FILE="$TMP_DIR/crash-twice.count" FAKE_CRASH_TIMES=9 \
  "$WRAPPER" -- "$TMP_DIR/fake-service-crash.sh" >"$TMP_DIR/crash-twice.log" 2>&1
status=$?
set -e
if [[ "$status" -ne 65 || "$(cat "$TMP_DIR/crash-twice.count")" != 2 ]]; then
  echo "FAIL: a build service that crashes again must fail after exactly one rerun, got status $status after $(cat "$TMP_DIR/crash-twice.count") runs" >&2
  cat "$TMP_DIR/crash-twice.log" >&2
  exit 1
fi
# The rerun builds without the compilation cache when the crashed build had it on
# (nightly-next on ultra1-glaeda, 2026-11-27: every attempt on the kept CAS crashed).
cat >"$TMP_DIR/fake-cas-crash.sh" <<'EOF2'
#!/usr/bin/env bash
count_file="$FAKE_CRASH_COUNT_FILE"
runs=$(( $(cat "$count_file" 2>/dev/null || echo 0) + 1 ))
echo "$runs" >"$count_file"
echo "fake build run $runs args: $*"
for arg in "$@"; do
  if [[ "$arg" == COMPILATION_CACHE_ENABLE_CACHING=YES ]]; then
    echo "error: unexpected service error: The Xcode build system has crashed. Build again to continue."
    exit 65
  fi
done
echo "** BUILD SUCCEEDED **"
EOF2
chmod +x "$TMP_DIR/fake-cas-crash.sh"
set +e
FAKE_CRASH_COUNT_FILE="$TMP_DIR/crash-cas.count" \
  "$WRAPPER" -- "$TMP_DIR/fake-cas-crash.sh" -scheme cmux COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_LIMIT_SIZE=1 \
  >"$TMP_DIR/crash-cas.log" 2>&1
status=$?
set -e
if [[ "$status" -ne 0 || "$(cat "$TMP_DIR/crash-cas.count")" != 2 ]] \
  || ! grep -q 'building once more, without the compilation cache' "$TMP_DIR/crash-cas.log" \
  || ! grep -q 'fake build run 2 args: -scheme cmux COMPILATION_CACHE_ENABLE_CACHING=NO COMPILATION_CACHE_LIMIT_SIZE=1$' "$TMP_DIR/crash-cas.log"; then
  echo "FAIL: a build service crash with the compilation cache on must rerun with it off, got status $status" >&2
  cat "$TMP_DIR/crash-cas.log" >&2
  exit 1
fi
# A cached build compiles Swift one file per job (Xcode 27.2 crashes replaying a
# cached batch job); the crash rerun above dropped it with the cache.
if ! grep -q 'fake build run 1 args: -scheme cmux COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_LIMIT_SIZE=1 SWIFT_ENABLE_BATCH_MODE=NO$' "$TMP_DIR/crash-cas.log"; then
  echo "FAIL: a build with the compilation cache on must turn Swift batch mode off" >&2
  cat "$TMP_DIR/crash-cas.log" >&2
  exit 1
fi

# A corrupted XCBuildData database is a build-service failure too. The retry
# keeps the derived-data products and cache, but recreates the build database.
cat >"$TMP_DIR/fake-build-database.sh" <<'EOF3'
#!/usr/bin/env bash
derived="${FAKE_DATABASE_DERIVED:?}"
count_file="${FAKE_DATABASE_COUNT_FILE:?}"
runs=$(( $(cat "$count_file" 2>/dev/null || echo 0) + 1 ))
echo "$runs" >"$count_file"
database="$derived/Build/Intermediates.noindex/XCBuildData/build.db"
if (( runs <= FAKE_DATABASE_FAILURES )); then
  mkdir -p "$(dirname "$database")"
  echo "stale database" >"$database"
  echo "error: accessing build database \"$database\": disk I/O error"
  echo "The build service has encountered an internal inconsistency error: unexpected incomplete target: target-1 (started: 2, completed: 1)"
  echo "** BUILD FAILED **"
  exit 65
fi
if [[ -e "$database" ]]; then
  echo "stale build database survived the retry"
  exit 66
fi
echo "** BUILD SUCCEEDED **"
EOF3
chmod +x "$TMP_DIR/fake-build-database.sh"
mkdir -p "$TMP_DIR/database-dd/Build/Products"
set +e
FAKE_DATABASE_DERIVED="$TMP_DIR/database-dd" FAKE_DATABASE_COUNT_FILE="$TMP_DIR/database.count" FAKE_DATABASE_FAILURES=1 \
  "$WRAPPER" -- "$TMP_DIR/fake-build-database.sh" -derivedDataPath "$TMP_DIR/database-dd" >"$TMP_DIR/database.log" 2>&1
status=$?
set -e
if [[ "$status" -ne 0 || "$(cat "$TMP_DIR/database.count")" != 2 ]] \
  || ! grep -q 'removed .*XCBuildData and building once more' "$TMP_DIR/database.log"; then
  echo "FAIL: a damaged build database must be removed and retried once, got status $status after $(cat "$TMP_DIR/database.count" 2>/dev/null || echo 0) runs" >&2
  cat "$TMP_DIR/database.log" >&2
  exit 1
fi
"$WRAPPER" -- "$TMP_DIR/fake-xcodebuild.sh" -scheme cmux COMPILATION_CACHE_ENABLE_CACHING=YES SWIFT_ENABLE_BATCH_MODE=YES >"$TMP_DIR/batch-given.log" 2>&1
if ! grep -q 'fake xcodebuild args: -scheme cmux COMPILATION_CACHE_ENABLE_CACHING=YES SWIFT_ENABLE_BATCH_MODE=YES$' "$TMP_DIR/batch-given.log"; then
  echo "FAIL: a caller's own SWIFT_ENABLE_BATCH_MODE must be kept" >&2
  cat "$TMP_DIR/batch-given.log" >&2
  exit 1
fi
"$WRAPPER" -- "$TMP_DIR/fake-xcodebuild.sh" -scheme cmux >"$TMP_DIR/no-cache.log" 2>&1
if grep -q 'SWIFT_ENABLE_BATCH_MODE' "$TMP_DIR/no-cache.log"; then
  echo "FAIL: a build without the compilation cache must keep batch mode" >&2
  cat "$TMP_DIR/no-cache.log" >&2
  exit 1
fi
# A crash on a kept host build root marks it for nightly_build_state.prune_host.
mkdir -p "$TMP_DIR/host-root"
set +e
CMUX_NIGHTLY_HOST_ROOT="$TMP_DIR/host-root" FAKE_CRASH_COUNT_FILE="$TMP_DIR/crash-mark.count" \
  "$WRAPPER" -- "$TMP_DIR/fake-cas-crash.sh" COMPILATION_CACHE_ENABLE_CACHING=YES >"$TMP_DIR/crash-mark.log" 2>&1
status=$?
set -e
if [[ "$status" -ne 0 || ! -f "$TMP_DIR/host-root/xcode-service-crashed" ]]; then
  echo "FAIL: a build service crash must mark the host build root, got status $status" >&2
  cat "$TMP_DIR/crash-mark.log" >&2
  exit 1
fi
# A plain compile error never reruns.
set +e
FAKE_XCODEBUILD_ERRORS=1 FAKE_XCODEBUILD_STATUS=65 \
  "$WRAPPER" -- "$TMP_DIR/fake-xcodebuild.sh" -scheme cmux >"$TMP_DIR/no-crash.log" 2>&1
set -e
if grep -q '^::warning::xcodebuild: the Xcode build service crashed' "$TMP_DIR/no-crash.log"; then
  echo "FAIL: a compile error must not be retried as a build service crash" >&2
  exit 1
fi

echo "PASS: xcodebuild failures retain diagnostics, quiet builds emit heartbeats, stalled builds end, and build-service failures retry once"
