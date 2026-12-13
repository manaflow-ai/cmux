#!/usr/bin/env bash
# The rest bench, on the ios-live slot you hold (DEBUG and Demo builds only): what the app's main thread runs
# while nothing changes on screen.
#
# It puts this checkout's change into the slot's app (`ios-live swap`), launches the app on the stress fleet with
# `CMUX_MOBILE_REST_BENCH` (CmuxMobileShell `RestBench`): the app goes to one screen by itself, waits, and reads the
# main thread's CPU clock once a second. Each window is one `RESTBENCH {json}` line (CPU ms, each second's, the
# list probe's counts). The thread's CPU clock does not move with the host's load, so runs on a busy host compare.
#
# Usage:
#   rest-bench.sh [--no-swap] [--bench all|only:PHASE] [--fix LIST] [--mock N] [--sample SECONDS]
#                 [--label NAME] [--out DIR] [--timeout SECONDS] [--env KEY=VALUE]...
#
#   --bench     all (default): every phase in one launch (Chief, Workspaces, a still chat, a Mac's changes under
#               it, a busy fleet, a streaming turn, the way back); only:chat-busy, only:chat-stream or only:chat:
#               that phase alone for 30 s (CMUX_MOBILE_REST_ONLY_S)
#   --fix LIST  CMUX_MOBILE_REST_FIX for this launch (scope,cover,clock,tapback,page or all): the at-rest switches forced on
#   --mock N    CMUX_MOBILE_STRESS_MOCK: the stress fleet's workspaces (default 40)
#   --sample S  once the phase of `only:` began, `sample` the app's process on the slot's Mac for S seconds (1 ms
#               apart) and save the call tree beside the lines: which functions the main thread ran. Sampling
#               stops the process for each sample, so read CPU numbers from runs without it.
#   --label     a name for the saved files (default: the bench and the fix)
#   --out DIR   where the files go (default artifacts/rest-bench)
#
# Needs a slot: `scripts/ios-live/ios-live lease take 120` first. Output: the RESTBENCH lines on stdout and
# DIR/<UTC time>-<label>.log (with the host's load at launch as its first line), .stalls.log (the launch's holds of
# 25 ms or more with their stacks) and, with --sample, .sample.txt.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
top="$(git -C "$here" rev-parse --show-toplevel)"
live="$top/scripts/ios-live/ios-live"
die() { echo "rest-bench: $*" >&2; exit 1; }

swap=1; bench=all; fix=""; mock=40; sample=0; label=""; out=""; timeout=600; extra=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-swap) swap=0; shift ;;
    --bench) bench="${2:?--bench all|only:PHASE}"; shift 2 ;;
    --fix) fix="${2:-}"; shift 2 ;;
    --mock) mock="${2:?--mock N}"; shift 2 ;;
    --sample) sample="${2:?--sample SECONDS}"; shift 2 ;;
    --label) label="${2:?--label NAME}"; shift 2 ;;
    --out) out="${2:?--out DIR}"; shift 2 ;;
    --timeout) timeout="${2:?--timeout SECONDS}"; shift 2 ;;
    --env) [[ "${2:-}" == [A-Z_]*=* ]] || die "--env KEY=VALUE"; extra+=("$2"); shift 2 ;;
    -h|--help) awk 'NR > 1 && /^set -/ {exit} NR > 1' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument $1 (--help)" ;;
  esac
done
[[ "$bench" =~ ^(all|only:[a-z-]+)$ ]] || die "--bench all|only:PHASE"
[[ "$sample" =~ ^[0-9]+$ && "$timeout" =~ ^[0-9]+$ && "$mock" =~ ^[0-9]+$ ]] || die "--sample, --timeout and --mock take numbers"
[[ "$fix" =~ ^[a-z,]*$ ]] || die "--fix takes names and commas"
label="${label:-${bench/:/-}-${fix:-control}}"
[[ "$label" =~ ^[A-Za-z0-9._-]+$ ]] || die "--label takes letters, digits, . _ -"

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
echo "rest-bench: slot $host/$slot, owner $owner" >&2

# A command on the slot's Mac, as ios-live reaches it (a preview host is named by its pool when reach knows the flag).
on_host() {  # its stdin goes to the command
  local flag=()
  if [[ ",aws-m4pro-1,cmux10s-mac-mini,cmux11s-mac-mini," == *",$host,"* ]] && grep -q -- '"--for-pool"' "$(command -v reach)" 2>/dev/null; then
    flag=(--for-pool tip-preview)
  fi
  REACH_AUTO_LEASE=0 reach ${flag[@]+"${flag[@]}"} "$host" "$@" 2> >(grep -v -e '^mux_client_request_session' -e '^ControlSocket .* already exists' >&2 || true)
}
root="ios-live/slots/$slot"

# detached LOG ARGS: host.sh ARGS on the slot, in its own session (setsid, two forks, as host.sh starts a test run),
# its output in ~/LOG and its exit code in ~/LOG.rc. A busy host drops a connection during a long command
# (aws-m4pro-7 at load 700, 2026-12-05: a build and a relaunch each died with theirs; nohup alone did too).
slots=3; [[ ",aws-m4pro-1,cmux10s-mac-mini,cmux11s-mac-mini," != *",$host,"* ]] || slots=6
hostsh_ref="$(git merge-base HEAD origin/feat-cmux-next 2>/dev/null || true)"
detached() {
  local log="$1" args="$2" py run
  py='import os, sys
if os.fork(): sys.exit(0)
os.setsid()
if os.fork(): os._exit(0)
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
os.dup2(os.open(os.devnull, os.O_RDONLY), 0); os.dup2(fd, 1); os.dup2(fd, 2); os.closerange(3, 1024)
os.execvp("bash", ["bash", "-c", sys.argv[2]])'
  run="cd ~; f=\$(ls -t ~/ios-live/bin/$hostsh_ref/host.sh ~/ios-live/bin/*/host.sh 2>/dev/null | head -n 1); IOS_LIVE_SLOT=$slot IOS_LIVE_SLOTS_PER_HOST=$slots IOS_LIVE_MIN_FREE_GIB=${IOS_LIVE_MIN_FREE_GIB:-40} bash \$f $args; echo \$? > ~/$log.rc"
  on_host "rm -f ~/$log.rc; python3 -I -c $(printf '%q' "$py") \$HOME/$log $(printf '%q' "$run")"
}
# wait_rc LOG SECONDS: the exit code of a detached command, once it has one (nothing: it did not end in time).
wait_rc() {
  local log="$1" until=$(( $(date +%s) + $2 )) rc=""
  while [[ -z "$rc" ]] && (( $(date +%s) < until )); do
    sleep "${3:-15}"
    rc="$(on_host "cat ~/$log.rc 2>/dev/null" 2>/dev/null | tr -d '[:space:]' || true)"
  done
  echo "$rc"
}

if [[ "$swap" == 1 ]]; then
  # Against the newest commit of this branch that is on origin: only what is not pushed is sent
  # (ios-live's own base is the merge base with feat-cmux-next, a whole long branch).
  base=""
  if u="$(git rev-parse -q --verify '@{upstream}' 2>/dev/null)"; then base="$(git merge-base HEAD "$u" 2>/dev/null || true)"; fi
  base="${IOS_LIVE_BASE:-${base:-$(git merge-base HEAD origin/feat-cmux-next)}}"
  # The change as ios-live sends it (its make_patch).
  idx="$(mktemp)"; patch="$(mktemp)"
  cp "$(git rev-parse --path-format=absolute --git-path index)" "$idx"
  GIT_INDEX_FILE="$idx" git add -A -- cmux-next-ios scripts >/dev/null 2>&1 || true
  GIT_INDEX_FILE="$idx" git diff --cached --binary "$base" >"$patch"
  rm -f "$idx"
  # The build runs detached (see `detached`). The patch goes over reach's stdin (ssh): from a lane VM, whose
  # broker relay carries none, use `ios-live swap` and then --no-swap.
  log="$root/logs/rest-bench-swap.log"
  echo "rest-bench: swap on $host/$slot (base ${base:0:12}, patch $(wc -c <"$patch" | tr -d ' ') bytes); a build takes minutes on a busy host" >&2
  on_host "mkdir -p ~/ios-live/incoming && cat > ~/ios-live/incoming/rest-bench.patch" <"$patch" || die "could not send the patch to $host"
  rm -f "$patch"
  detached "$log" "swap $(printf '%q' "$owner") $base ios-live/incoming/rest-bench.patch" || die "could not start the swap on $host"
  rc="$(wait_rc "$log" "${CHAT_BENCH_SWAP_TIMEOUT:-3600}")"
  [[ -n "$rc" ]] || die "the swap did not end in ${CHAT_BENCH_SWAP_TIMEOUT:-3600} s; it may still be building (log: $host:~/$log; then --no-swap)"
  if [[ "$rc" != 0 ]]; then
    on_host "grep -E 'error:|ios-live:' ~/$log | sort -u | head -n 40; tail -n 5 ~/$log" >&2 || true
    die "the swap failed (rc $rc; the full log is on $host in ~/$root/logs/build-*.log)"
  fi
  "$live" lease beat 120 >/dev/null 2>&1 || true
fi

envs=(
  CMUX_MOBILE_MOCK_AUTH=1
  "CMUX_MOBILE_STRESS_MOCK=$mock"
  CMUX_MOBILE_STRESS_MOCK_RATE=0
  CMUX_MOBILE_STRESS_HISTORY=200
  CMUX_MOBILE_STRESS_STREAM=0
  CMUX_MOBILE_STALL_STACKS=25
  "CMUX_MOBILE_REST_BENCH=$bench"
)
[[ -z "$fix" ]] || envs+=("CMUX_MOBILE_REST_FIX=$fix")
envs+=(${extra[@]+"${extra[@]}"})
find_log="find ~/$root/sims -path '*/Documents/rest-bench.log' -newer ~/$root/launch.env 2>/dev/null | head -n 1"
cleanup() { on_host "rm -f ~/$root/launch.env" >/dev/null 2>&1 || true; }
trap cleanup EXIT
on_host "find ~/$root/sims -path '*/Documents/rest-bench.*' -delete 2>/dev/null; find ~/$root/sims -path '*/Documents/stall-stacks.log' -delete 2>/dev/null; printf '%s\n' $(printf '%q ' "${envs[@]}") > ~/$root/launch.env" \
  || die "could not write the launch environment on $host"
load="$(on_host "sysctl -n vm.loadavg; pgrep -x xcodebuild | wc -l" 2>/dev/null | tr '\n' ' ' || true)"

launched=""
for try in 1 2 3; do
  detached "$root/logs/rest-bench-launch.log" "relaunch $(printf '%q' "$owner") -cmux-mobile-no-restore -cmuxMobile.setupComplete YES -AppleLanguages '(en)' -AppleLocale en_US" \
    && [[ "$(wait_rc "$root/logs/rest-bench-launch.log" 600 5)" == 0 ]] && { launched=1; break; }
  echo "rest-bench: relaunch $try did not go through on $host/$slot: $(on_host "tail -n 2 ~/$root/logs/rest-bench-launch.log" 2>/dev/null | tr '\n' ' ')" >&2
  sleep 20
done
[[ -n "$launched" ]] || die "the relaunch failed on $host/$slot"
echo "rest-bench: launched $label (host load and xcodebuilds: $load); waiting for RESTBENCH done (at most ${timeout} s)" >&2

stamp="$(date -u +%Y%m%dT%H%M%SZ)"; out="${out:-$top/artifacts/rest-bench}"; mkdir -p "$out"
deadline=$(( $(date +%s) + timeout )); lines=""; seen=0; sampled=0
while :; do
  sleep 5
  lines="$(on_host "f=\$($find_log); [ -n \"\$f\" ] && cat \"\$f\"" 2>/dev/null || true)"
  count="$(grep -c '^RESTBENCH' < <(printf '%s\n' "$lines") || true)"
  if (( count > seen )); then
    printf '%s\n' "$lines" | grep '^RESTBENCH' | tail -n "$((count - seen))"
    seen="$count"
  fi
  if (( sample > 0 && sampled == 0 )) && grep -q '"phase":"only-start"' < <(printf '%s\n' "$lines"); then
    sampled=1
    # The slot's app: the one process whose executable is inside the slot's simulator.
    on_host "pid=\$(pgrep -n -f \"slots/$slot/sims/.*/CmuxMobileApp -cmux-mobile-no-restore\"); [ -n \"\$pid\" ] && sample \$pid $sample 1 -file \$HOME/$root/rest-sample.txt >/dev/null 2>&1; cat \$HOME/$root/rest-sample.txt" >"$out/$stamp-$label.sample.txt" 2>/dev/null \
      || echo "rest-bench: the sample did not come back" >&2
  fi
  grep -q '"phase":"done"' < <(printf '%s\n' "$lines") && break
  if (( $(date +%s) > deadline )); then
    echo "rest-bench: no RESTBENCH done in ${timeout} s ($seen lines came)" >&2
    lines="$lines"$'\nTIMEOUT'
    break
  fi
done
{ echo "HOST $host/$slot load $load label $label"; printf '%s\n' "$lines" | grep '^RESTBENCH' || true; } >"$out/$stamp-$label.log"
on_host "f=\$(find ~/$root/sims -path '*/Documents/stall-stacks.log' -newer ~/$root/launch.env 2>/dev/null | head -n 1); [ -n \"\$f\" ] && cat \"\$f\"" >"$out/$stamp-$label.stalls.log" 2>/dev/null || true
[[ -s "$out/$stamp-$label.stalls.log" ]] || rm -f "$out/$stamp-$label.stalls.log"
"$live" lease beat 120 >/dev/null 2>&1 || true
echo "rest-bench: saved $out/$stamp-$label.log" >&2
[[ "$lines" != *TIMEOUT ]] || exit 1
