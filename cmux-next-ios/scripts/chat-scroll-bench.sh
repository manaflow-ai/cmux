#!/usr/bin/env bash
# The agent chat transcript's scroll bench, on the ios-live slot you hold (DEBUG and Demo builds only).
#
# It puts this checkout's change into the slot's app (`ios-live swap`), launches the app on a long stress chat that
# opens by itself and pages its history from the in-app stress Mac, and waits for the bench in the app
# (CmuxMobileAgentChat `ChatScrollBench`) to scroll it: a slow drag, flings to the chat's first turn and back, jumps
# to top and bottom, and a fling with direction changes, once with the chat idle and once while a turn streams.
# Each phase is one `CHATBENCH {json}` line: slow frames, rows that moved on screen by more than the scroll
# (`shift`), rows that changed height on screen (`resize`), blank bands, waits at the end of the loaded history
# (`edge`), jump times, turns in memory and on disk, memory and CPU.
#
# Usage:
#   chat-scroll-bench.sh [--no-swap] [--history N] [--timeout SECONDS] [--env KEY=VALUE]...
#
#   --no-swap        run the app that is on the slot again (no rebuild)
#   --history N      earlier turns in the chat (CMUX_MOBILE_STRESS_HISTORY, default 200)
#   --timeout S      the longest wait for `CHATBENCH done` (default 360)
#   --env KEY=VALUE  one more launch environment line (CMUX_MOBILE_CHAT_BENCH_SPEED=8000,
#                    CMUX_MOBILE_CHAT_BENCH_EDGE_S=45, CMUX_MOBILE_CHAT_BENCH_PASSES=idle,stream,
#                    CMUX_MOBILE_STRESS_MOCK_SPEED=1)
#
# Needs a slot: `scripts/ios-live/ios-live lease take 120` first (the script extends the lease while it waits).
# Output: the CHATBENCH lines on stdout, and artifacts/chat-bench/<UTC time>.json (the app's whole report),
# .log (the lines) and .png (the screen at the end).
#
# The app's launch environment goes through the slot's launch.env (what `ios-live relaunch` launches with),
# written before the launch and removed when the script ends, so the slot's next relaunch is a plain one.
# A plain slot build has no live code log, so `ios-live log` shows nothing: the lines are read from the app's
# Documents/chat-bench.log in the slot's simulator.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
top="$(git -C "$here" rev-parse --show-toplevel)"
live="$top/scripts/ios-live/ios-live"
die() { echo "chat-scroll-bench: $*" >&2; exit 1; }

swap=1; history=200; timeout=360; extra=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-swap) swap=0; shift ;;
    --history) history="${2:?--history N}"; shift 2 ;;
    --timeout) timeout="${2:?--timeout SECONDS}"; shift 2 ;;
    --env) [[ "${2:-}" == [A-Z_]*=* ]] || die "--env KEY=VALUE"; extra+=("$2"); shift 2 ;;
    -h|--help) awk 'NR > 1 && /^set -/ {exit} NR > 1' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument $1 (--help)" ;;
  esac
done
[[ "$history" =~ ^[0-9]+$ && "$timeout" =~ ^[0-9]+$ ]] || die "--history and --timeout take whole numbers"

cd "$top"
# The slot this checkout's owner holds (ios-live's own record of it).
owner="$("$live" whoami)"
held="${XDG_CACHE_HOME:-$HOME/.cache}/ios-live/held-$(printf '%s' "$owner" | tr -c 'A-Za-z0-9._-' '_')"
if [[ -n "${IOS_LIVE_AT:-}" ]]; then
  host="${IOS_LIVE_AT%/*}"; slot="${IOS_LIVE_AT##*/}"
else
  [[ -s "$held" ]] || die "you ($owner) hold no slot: scripts/ios-live/ios-live lease take 120"
  read -r host slot <"$held"
fi
[[ -n "$host" && "$slot" =~ ^[1-9][0-9]?$ ]] || die "no slot in $held"
"$live" lease beat 120 >/dev/null || die "the lease on $host/$slot is not yours any more: scripts/ios-live/ios-live lease take 120"
echo "chat-scroll-bench: slot $host/$slot, owner $owner" >&2

# A command on the slot's Mac, as ios-live reaches it (a preview host is named by its pool when reach knows the flag).
on_host() {
  local flag=()
  if [[ ",aws-m4pro-1,cmux10s-mac-mini,cmux11s-mac-mini," == *",$host,"* ]] && grep -q -- '"--for-pool"' "$(command -v reach)" 2>/dev/null; then
    flag=(--for-pool tip-preview)
  fi
  REACH_AUTO_LEASE=0 reach ${flag[@]+"${flag[@]}"} "$host" "$@" 2> >(grep -v -e '^mux_client_request_session' -e '^ControlSocket .* already exists' >&2 || true)
}
root="ios-live/slots/$slot"

if [[ "$swap" == 1 ]]; then
  # Against the newest commit of this branch that is on origin: only what is not pushed rides in the command
  # (ios-live's own base is the merge base with feat-cmux-next, a whole long branch).
  base=""
  if u="$(git rev-parse -q --verify '@{upstream}' 2>/dev/null)"; then base="$(git merge-base HEAD "$u" 2>/dev/null || true)"; fi
  echo "chat-scroll-bench: swap (against ${base:+${base:0:12}, }your change as a patch); a warm build takes a few minutes on a busy host" >&2
  IOS_LIVE_BASE="${IOS_LIVE_BASE:-$base}" IOS_LIVE_CMD_MAX="${IOS_LIVE_CMD_MAX:-240000}" "$live" swap \
    || die "the swap failed (a compile error is in the lines above; the full log is on $host in ~/$root/logs/build-*.log)"
fi

# The launch environment, and no result of an earlier run left to read.
envs=(
  CMUX_MOBILE_MOCK_AUTH=1
  CMUX_MOBILE_STRESS_MOCK=3
  CMUX_MOBILE_STRESS_MOCK_RATE=0
  "CMUX_MOBILE_STRESS_HISTORY=$history"
  CMUX_MOBILE_STRESS_STREAM=0
  CMUX_MOBILE_CHAT_BENCH=1
)
envs+=(${extra[@]+"${extra[@]}"})
find_log="find ~/$root/sims -path '*/Documents/chat-bench.log' -newer ~/$root/launch.env 2>/dev/null | head -n 1"
cleanup() { on_host "rm -f ~/$root/launch.env" >/dev/null 2>&1 || true; }
trap cleanup EXIT
on_host "find ~/$root/sims -path '*/Documents/chat-bench.*' -delete 2>/dev/null; printf '%s\n' $(printf '%q ' "${envs[@]}") > ~/$root/launch.env" \
  || die "could not write the launch environment on $host"

"$live" relaunch -cmux-mobile-no-restore -cmuxMobile.setupComplete YES -AppleLanguages '(en)' -AppleLocale en_US >/dev/null \
  || die "the relaunch failed on $host/$slot"
echo "chat-scroll-bench: launched; waiting for CHATBENCH done (at most ${timeout} s)" >&2

deadline=$(( $(date +%s) + timeout )); beat=$(( $(date +%s) + 240 )); lines=""; seen=0
while :; do
  sleep 10
  lines="$(on_host "f=\$($find_log); [ -n \"\$f\" ] && cat \"\$f\"" 2>/dev/null || true)"
  count="$(grep -c '^CHATBENCH' < <(printf '%s\n' "$lines") || true)"
  if (( count > seen )); then
    printf '%s\n' "$lines" | grep '^CHATBENCH' | tail -n "$((count - seen))"
    seen="$count"
  fi
  grep -q '^CHATBENCH done' < <(printf '%s\n' "$lines") && break
  if (( $(date +%s) > deadline )); then
    echo "chat-scroll-bench: no CHATBENCH done in ${timeout} s ($seen lines came)" >&2
    lines="$lines"$'\nTIMEOUT'
    break
  fi
  if (( $(date +%s) > beat )); then "$live" lease beat 120 >/dev/null 2>&1 || true; beat=$(( $(date +%s) + 240 )); fi
done

stamp="$(date -u +%Y%m%dT%H%M%SZ)"; out="$top/artifacts/chat-bench"; mkdir -p "$out"
printf '%s\n' "$lines" | grep '^CHATBENCH' >"$out/$stamp.log" || true
on_host "f=\$($find_log); [ -n \"\$f\" ] && cat \"\${f%.log}.json\"" >"$out/$stamp.json" 2>/dev/null || true
[[ -s "$out/$stamp.json" ]] || rm -f "$out/$stamp.json"
"$live" shot "$out/$stamp.png" >/dev/null 2>&1 || echo "chat-scroll-bench: no screenshot came back" >&2
"$live" lease beat 120 >/dev/null 2>&1 || true
echo "chat-scroll-bench: saved $out/$stamp.log$([[ -s "$out/$stamp.json" ]] && echo ", $stamp.json")$([[ -s "$out/$stamp.png" ]] && echo ", $stamp.png")" >&2
[[ "$lines" != *TIMEOUT ]] || exit 1
grep -q '"ok":true' "$out/$stamp.log" || { echo "chat-scroll-bench: the run ended with an error (the summary line says which)" >&2; exit 1; }
