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
#   chat-scroll-bench.sh [--no-swap] [--history N] [--timeout SECONDS] [--dashboard HOST[:PORT]] [--env KEY=VALUE]...
#
#   --no-swap        run the app that is on the slot again (no rebuild)
#   --video          also record the simulator's screen for the whole run (a 540 px wide, 30 fps H.264 .mp4 beside the
#                    numbers). Recording loads the host, so read frame times from a run without it.
#   --history N      earlier turns in the chat (CMUX_MOBILE_STRESS_HISTORY, default 200)
#   --timeout S      the longest wait for `CHATBENCH done` (default 360)
#   --dashboard HOST[:PORT]  also send the run to the live performance dashboard (scripts/perf-dashboard.py): the app's
#                    sampler posts memory, CPU, frames and each bench step once a second to http://HOST:PORT/ingest
#                    (PORT default 17350; a `.ts.net` HOST over https). HOST is as the simulator sees it, on the
#                    slot's Mac: a private address or plain name of the collector's Mac, or, when that Mac cannot be
#                    reached from the slot's, 127.0.0.1 and a port forwarded to it
#                    (`ssh -N -R 17351:127.0.0.1:17350 SLOT_HOST`, then `--dashboard 127.0.0.1:17351`). App Transport
#                    Security refuses plain http to a 100.64.0.0/10 tailnet address. The sampler's own work is in
#                    the numbers, so compare runs made the same way.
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

swap=1; history=200; timeout=360; extra=(); video=0; dashboard=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-swap) swap=0; shift ;;
    --video) video=1; shift ;;
    --history) history="${2:?--history N}"; shift 2 ;;
    --timeout) timeout="${2:?--timeout SECONDS}"; shift 2 ;;
    --dashboard) dashboard="${2:?--dashboard HOST[:PORT]}"; shift 2
      [[ "$dashboard" =~ ^[A-Za-z0-9._-]{1,64}(:[0-9]{1,5})?$ ]] || die "--dashboard HOST[:PORT] (letters, digits, . _ -)" ;;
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
  log="$root/logs/chat-bench-swap.log"
  echo "chat-scroll-bench: swap on $host/$slot (base ${base:0:12}, patch $(wc -c <"$patch" | tr -d ' ') bytes); a build takes minutes on a busy host" >&2
  on_host "mkdir -p ~/ios-live/incoming && cat > ~/ios-live/incoming/chat-bench.patch" <"$patch" || die "could not send the patch to $host"
  rm -f "$patch"
  detached "$log" "swap $(printf '%q' "$owner") $base ios-live/incoming/chat-bench.patch" || die "could not start the swap on $host"
  rc="$(wait_rc "$log" "${CHAT_BENCH_SWAP_TIMEOUT:-3600}")"
  [[ -n "$rc" ]] || die "the swap did not end in ${CHAT_BENCH_SWAP_TIMEOUT:-3600} s; it may still be building (log: $host:~/$log; then --no-swap)"
  if [[ "$rc" != 0 ]]; then
    on_host "grep -E 'error:|ios-live:' ~/$log | sort -u | head -n 40; tail -n 5 ~/$log" >&2 || true
    die "the swap failed (rc $rc; the full log is on $host in ~/$root/logs/build-*.log)"
  fi
  "$live" lease beat 120 >/dev/null 2>&1 || true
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
# The app stores a switch a launch argument set, so the dashboard's is put back when the run ends: the slot's
# next launch samples nothing.
cleanup() {
  on_host "rm -f ~/$root/launch.env" >/dev/null 2>&1 || true
  # (Not the `cmux-dev://switch` link: iOS 27 asks "Open in cmux?" before a link `simctl openurl` sends.)
  [[ -z "$dashboard" ]] || on_host "b=\$(sed -n 's/.*\"bundle_id\": *\"\([^\"]*\)\".*/\1/p' ~/$root/state.json | head -n 1); xcrun simctl --set \$HOME/$root/sims spawn cmux-ios-live-$slot defaults delete \${b:-dev.cmux.mobile} devswitch.perf.dashboard" >/dev/null 2>&1 || true
}
dash_args=""
if [[ -n "$dashboard" ]]; then
  dash_args=" -devswitch.perf.dashboard on -devswitch.perf.dashboard.host ${dashboard%%:*}"
  [[ "$dashboard" != *:* ]] || dash_args+=" -devswitch.perf.dashboard.port ${dashboard##*:}"
fi
trap cleanup EXIT
on_host "find ~/$root/sims -path '*/Documents/chat-bench.*' -delete 2>/dev/null; printf '%s\n' $(printf '%q ' "${envs[@]}") > ~/$root/launch.env" \
  || die "could not write the launch environment on $host"

launched=""
for try in 1 2 3; do
  detached "$root/logs/chat-bench-launch.log" "relaunch $(printf '%q' "$owner") -cmux-mobile-no-restore -cmuxMobile.setupComplete YES -AppleLanguages '(en)' -AppleLocale en_US$dash_args" \
    && [[ "$(wait_rc "$root/logs/chat-bench-launch.log" 600 5)" == 0 ]] && { launched=1; break; }
  echo "chat-scroll-bench: relaunch $try did not go through on $host/$slot: $(on_host "tail -n 2 ~/$root/logs/chat-bench-launch.log" 2>/dev/null | tr '\n' ' ')" >&2
  sleep 20
done
[[ -n "$launched" ]] || die "the relaunch failed on $host/$slot"
# The recording, in its own session on the host (it must outlive this connection), stopped with an interrupt so
# the file is closed properly. In its own session, as `detached` runs host.sh: a dropped connection took a recorder
# under nohup with it.
rec="$root/chat-bench-rec"
if [[ "$video" == 1 ]]; then
  recpy='import os, signal, sys
if os.fork(): sys.exit(0)
os.setsid()
if os.fork(): os._exit(0)
open(sys.argv[1] + ".pid", "w").write(str(os.getpid()))
fd = os.open(sys.argv[1] + ".log", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
os.dup2(os.open(os.devnull, os.O_RDONLY), 0); os.dup2(fd, 1); os.dup2(fd, 2); os.closerange(3, 1024)
signal.signal(signal.SIGINT, signal.SIG_DFL)
os.execvp("xcrun", ["xcrun", "simctl", "--set", sys.argv[2], "io", sys.argv[3], "recordVideo", "--codec", "h264", "--force", sys.argv[1] + ".mov"])'
  on_host "rm -f ~/$rec.*; cd ~; python3 -I -c $(printf '%q' "$recpy") \$HOME/$rec \$HOME/$root/sims cmux-ios-live-$slot" \
    || echo "chat-scroll-bench: the recording did not start" >&2
fi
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
"$live" shot "$out/$stamp.png" >/dev/null 2>&1 || { sleep 5; "$live" shot "$out/$stamp.png" >/dev/null; } \
  || echo "chat-scroll-bench: no screenshot came back" >&2
if [[ "$video" == 1 ]]; then
  on_host "kill -INT \$(cat ~/$rec.pid); for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do kill -0 \$(cat ~/$rec.pid) 2>/dev/null || break; sleep 1; done; cat ~/$rec.log; /opt/homebrew/bin/ffmpeg -y -loglevel error -i ~/$rec.mov -vf scale=540:-2,fps=30 -c:v libx264 -crf 30 -preset veryfast -an ~/$rec.mp4; ls -l ~/$rec.mov ~/$rec.mp4" >"$out/$stamp.video.log" 2>&1 || true
  # A busy host drops a connection mid-copy: the copy is taken again until it is whole.
  size="$(on_host "stat -f %z ~/$rec.mp4 2>/dev/null" 2>/dev/null | tr -d '[:space:]' || true)"
  for try in 1 2 3 4; do
    on_host "cat ~/$rec.mp4" >"$out/$stamp.mp4" 2>/dev/null || true
    [[ -n "$size" && "$(stat -f %z "$out/$stamp.mp4" 2>/dev/null)" == "$size" ]] && break
    : >"$out/$stamp.mp4"
  done
  [[ -s "$out/$stamp.mp4" ]] || { rm -f "$out/$stamp.mp4"; echo "chat-scroll-bench: no recording came back ($host:~/$rec.log)" >&2; }
  on_host "rm -f ~/$rec.mov ~/$rec.mp4 ~/$rec.pid" >/dev/null 2>&1 || true
fi
"$live" lease beat 120 >/dev/null 2>&1 || true
echo "chat-scroll-bench: saved $out/$stamp.log$([[ -s "$out/$stamp.json" ]] && echo ", $stamp.json")$([[ -s "$out/$stamp.png" ]] && echo ", $stamp.png")$([[ -s "$out/$stamp.mp4" ]] && echo ", $stamp.mp4")" >&2
[[ "$lines" != *TIMEOUT ]] || exit 1
grep -q '"ok":true' "$out/$stamp.log" || { echo "chat-scroll-bench: the run ended with an error (the summary line says which)" >&2; exit 1; }
