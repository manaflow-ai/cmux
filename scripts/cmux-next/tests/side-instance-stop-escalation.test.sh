#!/usr/bin/env bash
# side-instance.sh stop escalates a wedged copy (and wedged helpers) from TERM to KILL after the configured grace
# period instead of waiting 30 s and exiting nonzero with the copy still running.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
t="$(mktemp -d)"
pids_to_clean=()
cleanup() {
  for p in "${pids_to_clean[@]+"${pids_to_clean[@]}"}"; do
    kill -KILL "$p" 2>/dev/null || true
  done
  rm -rf "$t"
}
trap cleanup EXIT

side_root="$t/side-root"
app="$side_root/demo/cmux.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/bin" "$t/bin"
printf 'app=%s\nstate=made\n' "$app" >"$side_root/demo/.side-instance"

# Stand-in PlistBuddy returning CFBundleExecutable=CmuxNext on both macOS and Linux.
cat >"$t/bin/plistbuddy" <<'PB'
#!/usr/bin/env bash
echo "CmuxNext"
PB
chmod +x "$t/bin/plistbuddy"

# Stand-in ps that reports the full executable path for tracked test pids (matching macOS `ps -o comm=`).
cat >"$t/bin/ps" <<'PS'
#!/usr/bin/env bash
map="$TEST_PS_MAP"
if [[ "${1:-}" == "-o" && "${2:-}" == "comm=" && "${3:-}" == "-p" ]]; then
  pid="$4"
  if kill -0 "$pid" 2>/dev/null && [[ -f "$map" ]]; then
    awk -v p="$pid" '$1 == p { $1=""; sub(/^ /, ""); print; exit }' "$map"
  fi
  exit 0
fi
if [[ "${1:-}" == "-axo" && "${2:-}" == "pid=,comm=" ]]; then
  if [[ -f "$map" ]]; then
    while read -r pid path; do
      [[ -n "$pid" ]] || continue
      if kill -0 "$pid" 2>/dev/null; then
        printf '%s %s\n' "$pid" "$path"
      fi
    done <"$map"
  fi
  exit 0
fi
exec /bin/ps "$@"
PS
chmod +x "$t/bin/ps"

# Case 1: wedged main app process ignores SIGTERM -> escalates to SIGKILL after 1 s and exits 0.
bash -c 'trap "" TERM; while true; do sleep 1; done' &
wedged_pid=$!
pids_to_clean+=("$wedged_pid")
printf '%s\n' "$wedged_pid" >"$side_root/demo/pid"
printf '%s %s/Contents/MacOS/CmuxNext\n' "$wedged_pid" "$app" >"$t/ps.map"

err_file="$t/case1.err"
start_s=$SECONDS
PATH="$t/bin:$PATH" TEST_PS_MAP="$t/ps.map" \
  CMUX_SIDE_ROOT="$side_root" \
  SIDE_INSTANCE_PLISTBUDDY="$t/bin/plistbuddy" \
  SIDE_INSTANCE_STOP_TERM_SECONDS=1 \
  SIDE_INSTANCE_STOP_KILL_SECONDS=3 \
  bash "$here/side-instance.sh" stop demo >"$t/case1.out" 2>"$err_file"
elapsed=$((SECONDS - start_s))
wait "$wedged_pid" 2>/dev/null || true

if kill -0 "$wedged_pid" 2>/dev/null; then
  echo "FAIL: wedged main process still alive after stop"; exit 1
fi
[[ ! -f "$side_root/demo/pid" ]] || { echo "FAIL: pid file not removed"; exit 1; }
grep -q "ignored TERM for 1 s, sending KILL" "$err_file" || { echo "FAIL: missing KILL escalation log:"; cat "$err_file"; exit 1; }
(( elapsed < 10 )) || { echo "FAIL: stop took ${elapsed}s (expected <10s)"; exit 1; }

# Case 2: healthy main app exits immediately on SIGTERM -> no KILL escalation.
bash -c 'trap "exit 0" TERM; while true; do sleep 1; done' &
healthy_pid=$!
pids_to_clean+=("$healthy_pid")
printf '%s\n' "$healthy_pid" >"$side_root/demo/pid"
printf '%s %s/Contents/MacOS/CmuxNext\n' "$healthy_pid" "$app" >"$t/ps.map"

err_file2="$t/case2.err"
PATH="$t/bin:$PATH" TEST_PS_MAP="$t/ps.map" \
  CMUX_SIDE_ROOT="$side_root" \
  SIDE_INSTANCE_PLISTBUDDY="$t/bin/plistbuddy" \
  SIDE_INSTANCE_STOP_TERM_SECONDS=2 \
  bash "$here/side-instance.sh" stop demo >"$t/case2.out" 2>"$err_file2"
wait "$healthy_pid" 2>/dev/null || true

if kill -0 "$healthy_pid" 2>/dev/null; then
  echo "FAIL: healthy main process still alive after stop"; exit 1
fi
if grep -q "sending KILL" "$err_file2"; then
  echo "FAIL: healthy process should not have needed KILL:"; cat "$err_file2"; exit 1
fi

# Case 3: wedged helper inside the bundle ignores SIGTERM -> escalated after SIDE_INSTANCE_STOP_HELPER_TERM_SECONDS.
bash -c 'trap "" TERM; while true; do sleep 1; done' &
helper_pid=$!
pids_to_clean+=("$helper_pid")
printf '%s %s/Contents/Resources/bin/cmux-tui\n' "$helper_pid" "$app" >"$t/ps.map"

err_file3="$t/case3.err"
PATH="$t/bin:$PATH" TEST_PS_MAP="$t/ps.map" \
  CMUX_SIDE_ROOT="$side_root" \
  SIDE_INSTANCE_PLISTBUDDY="$t/bin/plistbuddy" \
  SIDE_INSTANCE_STOP_HELPER_TERM_SECONDS=1 \
  SIDE_INSTANCE_STOP_KILL_SECONDS=3 \
  bash "$here/side-instance.sh" stop demo >"$t/case3.out" 2>"$err_file3"
wait "$helper_pid" 2>/dev/null || true

if kill -0 "$helper_pid" 2>/dev/null; then
  echo "FAIL: wedged helper process still alive after stop"; exit 1
fi
grep -q "ignored TERM for 1 s, sending KILL" "$err_file3" || { echo "FAIL: missing helper KILL log:"; cat "$err_file3"; exit 1; }

echo "PASS side-instance-stop-escalation"
