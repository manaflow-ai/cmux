# shellcheck shell=bash
# Reduce Motion for scripts/ci/cmux-next-ios-sim.sh reducemotion=1 (sourced; no top-level work).
# Tested with a fake xcrun by scripts/ci/tests/test_ios_sim_release_build.py.

# sim_reduce_motion UDID [SET]: Reduce Motion on in a booted simulator (its own com.apple.Accessibility
# domain, never the host's), then read back inside it; prints the value read, fails unless it is 1.
# A just-made iPhone can lose the write: a stock iPhone 17 Pro made fresh for a step's UI tests read back 0
# right after it, and the step failed before any test ran. So the write and its read-back repeat until the
# read gives 1, at most sim_reduce_motion_attempts times, sim_reduce_motion_pause seconds apart. A 1 counts
# only once it still reads 1 sim_reduce_motion_settle seconds later: iOS 27.2 resets the domain a few seconds
# after boot, so a write that read back 1 at once was gone by launch and the app saw isReduceMotionEnabled=false
# (2026-12-04, a stock iPhone 17 Pro on cmuxs-mac-mini-3; a write 12 s after boot stuck). Each missed attempt,
# a late 1 and a failure (with the attempts, the last value and the whole domain as the simulator has it) are
# reported on stderr.
sim_reduce_motion_attempts=15
sim_reduce_motion_pause=2
sim_reduce_motion_settle=5
sim_reduce_motion() {
  local udid=$1 set=${2:-} value="" attempt=0 status
  local c=(xcrun simctl)
  [[ -z "$set" ]] || c+=(--set "$set")
  while ((attempt < sim_reduce_motion_attempts)); do
    ((attempt == 0)) || sleep "$sim_reduce_motion_pause"
    attempt=$((attempt + 1))
    status=0
    "${c[@]}" spawn "$udid" defaults write com.apple.Accessibility ReduceMotionEnabled -bool true || status=$?
    if ((status == 0)); then
      "${c[@]}" spawn "$udid" notifyutil -p com.apple.accessibility.reduce.motion.status >/dev/null 2>&1 || true
      value="$("${c[@]}" spawn "$udid" defaults read com.apple.Accessibility ReduceMotionEnabled 2>&1)" || true
    else
      value="defaults write exited $status"
    fi
    if [[ "$value" == 1 ]]; then
      sleep "$sim_reduce_motion_settle"
      value="$("${c[@]}" spawn "$udid" defaults read com.apple.Accessibility ReduceMotionEnabled 2>&1)" || true
      [[ "$value" == 1 ]] || value="1, then $value after $sim_reduce_motion_settle s"
    fi
    if [[ "$value" == 1 ]]; then
      ((attempt == 1)) ||
        printf 'sim_reduce_motion: ReduceMotionEnabled read back 1 on attempt %s of %s\n' \
          "$attempt" "$sim_reduce_motion_attempts" >&2
      printf '%s\n' "$value"
      return 0
    fi
    printf "sim_reduce_motion: attempt %s of %s: ReduceMotionEnabled read back '%s'\n" \
      "$attempt" "$sim_reduce_motion_attempts" "$value" >&2
  done
  printf "sim_reduce_motion: ReduceMotionEnabled never read back 1 in %s: %s attempts (write, then read back), %s s apart; last value: '%s'\n" \
    "$udid" "$attempt" "$sim_reduce_motion_pause" "$value" >&2
  printf 'sim_reduce_motion: com.apple.Accessibility in %s now: %s\n' "$udid" \
    "$("${c[@]}" spawn "$udid" defaults read com.apple.Accessibility 2>&1 | tr '\n' ' ' | head -c 2000 || true)" >&2
  printf '%s\n' "$value"
  return 1
}

# reduce_motion_app_verdict LOG: what the app's DEBUG launch line (CmuxMobileApp.init) in LOG says
# UIKit reported: prints true, false or "not logged"; succeeds only for true.
reduce_motion_app_verdict() {
  local seen
  seen="$(printf '%s\n' "$1" | grep -o 'isReduceMotionEnabled=[a-z]*' | tail -n 1 || true)"
  seen="${seen#isReduceMotionEnabled=}"
  printf '%s\n' "${seen:-not logged}"
  [[ "$seen" == true ]]
}
