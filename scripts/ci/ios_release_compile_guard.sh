#!/usr/bin/env bash
# The iPhone app's Release compile of one commit on the build fleet: the compile the INTERNAL TestFlight archive does,
# as a fleet step (scripts/ci/cmux-next-ios-sim.sh release-build: FFI, xcodegen, an unsigned Release app for generic
# iOS Simulator, no DEBUG or demo conditions), so a commit the archive cannot compile is red before it merges and the
# builder never spends a 25-30 min archive cycle on it.
#
# Leo, 2026-11-29: "you guys absolutely need to be rushing to fix compile breaks man and compile breaking logic needs
# to be part of fast-guards absolutely". Measured 11-22..11-29: 64 of 172 finished INTERNAL runs failed; 28 of the 64
# were code that does not compile for the archive (14 Swift, 9 Rust FFI, 5 build inputs missing).
#
#   ios_release_compile_guard.sh SHA [TIMEOUT_S]
#
# Prints one word on stdout and exits by it:
#   pass  0   the fleet compiled the Release app at SHA
#   fail  1   the Release compile failed at SHA (its errors are in the step log above)
#   none  2   no verdict: no client, the controller refused or is unreachable, the step did not end in time, or it
#             failed outside the compile (setup, exit other than 1). The caller decides (a gate warns, the builder
#             builds as before).
# Needs CMUX_CI_CLIENT (.github/actions/fleet-client) or ~/.local/bin/cmux-ci. The step key is per commit, so a
# second caller for the same commit attaches to the same step (the controller answers a key with its step).
set -uo pipefail
sha="${1:-}"
timeout="${2:-1500}"
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "ios_release_compile_guard: SHA must be 40 lowercase hex, got '$sha'" >&2; echo none; exit 2; }
client="${CMUX_CI_CLIENT:-$HOME/.local/bin/cmux-ci}"
if ! [[ -x "$client" ]]; then
  echo "ios_release_compile_guard: no fleet client ($client)" >&2
  echo none; exit 2
fi
log="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/ios-release-compile-${sha:0:12}.log"
status=0
"$client" run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref "$sha" \
  --artifact artifacts/ios-sim/evidence.zip --no-supersede --key "cnx-ios-release-${sha:0:12}" \
  --arg release-build --timeout "$timeout" >"$log" 2>&1 || status=$?
# The step log goes to stderr, so the job shows the compiler's errors; stdout stays the one verdict word.
cat "$log" >&2
# The verdict is the step's own state, never the client's exit alone: exit 1 is also a refused submit (HTTP 409).
step="$(grep -o -E 'step [0-9a-f]{24}' "$log" | head -1 | cut -d' ' -f2)" || step=""
state="" code=""
if [[ -n "$step" ]]; then
  read -r state code < <("$client" status "$step" 2>/dev/null | python3 -I -c \
    'import json,sys; d=json.load(sys.stdin); print(d.get("state") or "-", d.get("exit_code") if d.get("exit_code") is not None else "-")' \
    2>/dev/null) || true
fi
echo "ios_release_compile_guard: step ${step:-none}: state ${state:-unread}, exit ${code:-unread}; client exit $status" >&2
case "$state:$code" in
  done:0|done:-) echo pass; exit 0 ;;
  failed:1) echo fail; exit 1 ;;
  *) echo none; exit 2 ;;
esac
