#!/usr/bin/env bash
# The Workspaces list bench (CMUX_LIST_BENCH, CmuxMobileShell/WorkspacesListBench.swift) on the ios-live slot you
# hold: the shared list fixture through the app's store, the phases of ~/Development/reports/metal-sidebar/PLAN.md,
# one ListBenchRecord line a phase. The slot must already run a build that has the bench (`ios-live up SHA`).
#
# Usage: list-bench-ios.sh --sha SHA [--fixture n500] [--appearance dark|light] [--phases open,fling,...] [--renderer old|metal]
#                          [--video] [--sample PHASE:SECONDS[:DELAY]] [--still STATE] [--out DIR] [--timeout S]
#                          [--content-size large] [--reduce-motion off] [--env KEY=VALUE]...
#   --sha SHA              the commit the slot's app must be built from (any form git resolves here; resolved to the
#                          full SHA). Before the launch the slot's state must name it as its base with no patch and no
#                          live patches, and the installed app's Info.plist CmuxMobileSourceCommit must equal it, or the
#                          run is refused: an `ios-live up` that failed (a short SHA the host could not fetch) left the
#                          slot's older app, and a whole round benched it with no error. host.json records both
#   --sample fling:20      `sample` (1 ms) of the app on the slot's host for 20 s from the phase's start mark
#   --sample launch:12     the same from the app's launch: the bench's store write of the fixture and the open's cold mount
#   --still top            hold a state (top, middle, bottom, collapsed, empty) and take a screenshot
#   --content-size large   the simulator's text size for the run (simctl's names: extra-small ... accessibility-
#                          extra-extra-extra-large). Set on every run and read back into host.json: the simulator keeps
#                          it across runs, and an accessibility size left by a stills run fits two rows on the screen
#   --reduce-motion off    Reduce Motion in the simulator for the run (off or on), set the same way and read back. The
#                          app's own reading (LISTBENCH-HOST) must match both, or the run is refused: with Reduce
#                          Motion left on in a slot the Metal list drew no animation while the UIKit list did
# Output (default artifacts/list-bench): <fixture>-<appearance>[-<label>].{jsonl,log,png,mp4,sample.txt,host.json}.
# The app's launch environment goes through the slot's launch.env (what `ios-live relaunch` launches with), written
# before the launch and removed when the script ends.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
top="$(git -C "$here" rev-parse --show-toplevel)"
live="$top/scripts/ios-live/ios-live"
die() { echo "list-bench-ios: $*" >&2; exit 1; }

fixture=n500; appearance=dark; phases="open,fling,collapse,drag,pin,insert-remove,stream"; renderer=old
video=0; sample=""; still=""; content_size=large; reduce_motion=off; sha=""; out="$top/artifacts/list-bench"; timeout=900; extra=(); label=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --sha) sha="${2:?}"; shift 2 ;;
    --fixture) fixture="${2:?}"; shift 2 ;;
    --appearance) appearance="${2:?}"; shift 2 ;;
    --phases) phases="${2:?}"; shift 2 ;;
    --renderer) renderer="${2:?}"; shift 2 ;;
    --video) video=1; shift ;;
    --sample) sample="${2:?}"; shift 2 ;;
    --still) still="${2:?}"; shift 2 ;;
    --out) out="${2:?}"; shift 2 ;;
    --label) label="${2:?}"; shift 2 ;;
    --content-size) content_size="${2:?}"; shift 2 ;;
    --reduce-motion) reduce_motion="${2:?}"; shift 2 ;;
    --timeout) timeout="${2:?}"; shift 2 ;;
    --env) [[ "${2:-}" == [A-Z_]*=* ]] || die "--env KEY=VALUE"; extra+=("$2"); shift 2 ;;
    -h|--help) awk 'NR > 1 && /^set -/ {exit} NR > 1' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument $1 (--help)" ;;
  esac
done
[[ "$fixture" =~ ^(n[0-9]+|empty)$ && "$appearance" =~ ^(dark|light)$ && "$renderer" =~ ^(old|metal)$ ]] || die "bad --fixture/--appearance/--renderer"
[[ "$content_size" =~ ^(extra-small|small|medium|large|extra-large|extra-extra-large|extra-extra-extra-large|accessibility-(medium|large|extra-large|extra-extra-large|extra-extra-extra-large))$ ]] \
  || die "bad --content-size $content_size"
[[ "$reduce_motion" =~ ^(on|off)$ ]] || die "bad --reduce-motion $reduce_motion (on or off)"
# UIKit's name for each size, as the app reports it (UIApplication.preferredContentSizeCategory).
case "$content_size" in
  extra-small) app_size=UICTContentSizeCategoryXS ;; small) app_size=UICTContentSizeCategoryS ;;
  medium) app_size=UICTContentSizeCategoryM ;; large) app_size=UICTContentSizeCategoryL ;;
  extra-large) app_size=UICTContentSizeCategoryXL ;; extra-extra-large) app_size=UICTContentSizeCategoryXXL ;;
  extra-extra-extra-large) app_size=UICTContentSizeCategoryXXXL ;;
  accessibility-medium) app_size=UICTContentSizeCategoryAccessibilityM ;;
  accessibility-large) app_size=UICTContentSizeCategoryAccessibilityL ;;
  accessibility-extra-large) app_size=UICTContentSizeCategoryAccessibilityXL ;;
  accessibility-extra-extra-large) app_size=UICTContentSizeCategoryAccessibilityXXL ;;
  accessibility-extra-extra-extra-large) app_size=UICTContentSizeCategoryAccessibilityXXXL ;;
esac
[[ "$phases" =~ ^[a-z,-]+$ && "$still" =~ ^[a-z]*$ && "$label" =~ ^[A-Za-z0-9_-]*$ ]] || die "bad --phases/--still/--label"
name="$fixture-$appearance${label:+-$label}"
[[ -n "$sha" ]] || die "--sha SHA: the commit the slot's app must be built from (the one you passed to ios-live up)"
want_sha="$(GIT_NO_LAZY_FETCH=1 git -C "$top" rev-parse -q --verify "$sha^{commit}" 2>/dev/null)" && [[ "$want_sha" =~ ^[0-9a-f]{40}$ ]] \
  || die "--sha $sha names no commit in this checkout (git fetch it first)"

cd "$top"
owner="$("$live" whoami)"
held="${XDG_CACHE_HOME:-$HOME/.cache}/ios-live/held-$(printf '%s' "$owner" | tr -c 'A-Za-z0-9._-' '_')"
if [[ -n "${IOS_LIVE_AT:-}" ]]; then host="${IOS_LIVE_AT%/*}"; slot="${IOS_LIVE_AT##*/}"
else [[ -s "$held" ]] || die "you ($owner) hold no slot: scripts/ios-live/ios-live lease take 120"; read -r host slot <"$held"; fi
[[ -n "$host" && "$slot" =~ ^[1-9][0-9]?$ ]] || die "no slot in $held"
"$live" lease beat 120 >/dev/null || die "the lease on $host/$slot is not yours any more"

on_host() {  # as chat-scroll-bench.sh reaches the slot's Mac; stdin goes to the command
  local flag=()
  if [[ ",aws-m4pro-1,cmux10s-mac-mini,cmux11s-mac-mini," == *",$host,"* ]] && grep -q -- '"--for-pool"' "$(command -v reach)" 2>/dev/null; then
    flag=(--for-pool tip-preview)
  fi
  REACH_AUTO_LEASE=0 reach ${flag[@]+"${flag[@]}"} "$host" "$@" 2> >(grep -v -e '^mux_client_request_session' -e '^ControlSocket .* already exists' >&2 || true)
}
root="ios-live/slots/$slot"
slots=3; [[ ",aws-m4pro-1,cmux10s-mac-mini,cmux11s-mac-mini," != *",$host,"* ]] || slots=6
hostsh_ref="$(git merge-base HEAD origin/feat-cmux-next 2>/dev/null || true)"
# A detached process on the host (its own session: a dropped connection does not end it).
spawn_py='import os, sys
if os.fork(): sys.exit(0)
os.setsid()
if os.fork(): os._exit(0)
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
os.dup2(os.open(os.devnull, os.O_RDONLY), 0); os.dup2(fd, 1); os.dup2(fd, 2); os.closerange(3, 1024)
os.execvp("bash", ["bash", "-c", sys.argv[2]])'
detached() {  # LOG COMMAND
  on_host "rm -f ~/$1.rc; python3 -I -c $(printf '%q' "$spawn_py") \$HOME/$1 $(printf '%q' "$2; echo \$? > ~/$1.rc")"
}
hostsh() { echo "cd ~; f=\$(ls -t ~/ios-live/bin/$hostsh_ref/host.sh ~/ios-live/bin/*/host.sh 2>/dev/null | head -n 1); IOS_LIVE_SLOT=$slot IOS_LIVE_SLOTS_PER_HOST=$slots IOS_LIVE_MIN_FREE_GIB=${IOS_LIVE_MIN_FREE_GIB:-40} bash \$f $1"; }
wait_rc() {
  local log="$1" until=$(( $(date +%s) + $2 )) rc=""
  while [[ -z "$rc" ]] && (( $(date +%s) < until )); do
    sleep 5
    rc="$(on_host "cat ~/$log.rc 2>/dev/null" 2>/dev/null | tr -d '[:space:]' || true)"
  done
  echo "$rc"
}

load_before="$(on_host 'sysctl -n vm.loadavg' 2>/dev/null | tr -d '{}' | xargs || true)"
envs=(
  CMUX_MOBILE_MOCK_AUTH=1
  "CMUX_LIST_BENCH=${still:+still}${still:-$phases}"
  "CMUX_LIST_BENCH_FIXTURES=$fixture"
  "CMUX_LIST_BENCH_APPEARANCE=$appearance"
  "CMUX_LIST_BENCH_RENDERER=$renderer"
  "CMUX_LIST_BENCH_HOST=$host/$slot"
  "CMUX_LIST_BENCH_HOST_LOAD=${load_before%% *}"
)
[[ -z "$still" ]] || envs+=("CMUX_LIST_BENCH_STILL=$still")
[[ "$renderer" != metal ]] || envs+=(CMUX_METAL_LIST=1)
envs+=(${extra[@]+"${extra[@]}"})
docs="find ~/$root/sims -path '*/Documents/list-bench.log' -newer ~/$root/launch.env 2>/dev/null | head -n 1"
cleanup() { on_host "rm -f ~/$root/launch.env" >/dev/null 2>&1 || true; }
trap cleanup EXIT
on_host "find ~/$root/sims -path '*/Documents/list-bench.*' -delete 2>/dev/null; printf '%s\n' $(printf '%q ' "${envs[@]}") > ~/$root/launch.env" \
  || die "could not write the launch environment on $host"
# The appearance of the device too (the system chrome around the app).
on_host "xcrun simctl --set ~/$root/sims ui cmux-ios-live-$slot appearance $appearance" >/dev/null 2>&1 || true
# The text size too, read back: a run at a size it did not ask for measures another list.
on_host "xcrun simctl --set ~/$root/sims ui cmux-ios-live-$slot content_size $content_size" >/dev/null 2>&1 || true
# simctl takes the sizes in lower case and may read one back otherwise ('extra-Small' for extra-small): compared lowered.
content_size_read="$(on_host "xcrun simctl --set ~/$root/sims ui cmux-ios-live-$slot content_size" 2>/dev/null | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]' || true)"
[[ "$content_size_read" == "$content_size" ]] || die "the simulator's text size reads '$content_size_read', not $content_size"
# Reduce Motion likewise (the simulator's own accessibility domain, never the host's), posted so the app reads it.
rm_bool=false; [[ "$reduce_motion" == on ]] && rm_bool=true
rm_want=0; [[ "$reduce_motion" == on ]] && rm_want=1
on_host "xcrun simctl --set ~/$root/sims spawn cmux-ios-live-$slot defaults write com.apple.Accessibility ReduceMotionEnabled -bool $rm_bool; xcrun simctl --set ~/$root/sims spawn cmux-ios-live-$slot notifyutil -p com.apple.accessibility.reduce.motion.status" >/dev/null 2>&1 || true
reduce_motion_read="$(on_host "xcrun simctl --set ~/$root/sims spawn cmux-ios-live-$slot defaults read com.apple.Accessibility ReduceMotionEnabled" 2>/dev/null | tr -d '[:space:]' || true)"
[[ "${reduce_motion_read:-0}" == "$rm_want" ]] || die "the simulator's Reduce Motion reads '$reduce_motion_read', not $reduce_motion"

# The build: the slot's state and the installed app must both be the commit asked for (see --sha).
slot_state="$(on_host "python3 -I -c 'import json,os,sys; d=json.load(open(sys.argv[1])); n=len(os.listdir(sys.argv[2])) if os.path.isdir(sys.argv[2]) else 0; print(d.get(\"base\") or \"-\", d.get(\"patch\") or \"none\", n, d.get(\"bundle_id\") or \"-\")' ~/$root/state.json ~/$root/live-patches" 2>/dev/null || true)"
read -r state_base state_patch state_live state_bundle <<<"$slot_state" || true
app_commit=""
if [[ -n "${state_bundle:-}" && "$state_bundle" != - ]]; then
  app_commit="$(on_host "a=\$(xcrun simctl --set ~/$root/sims get_app_container cmux-ios-live-$slot $state_bundle app) && plutil -extract CmuxMobileSourceCommit raw \"\$a/Info.plist\"" 2>/dev/null | tr -d '[:space:]' || true)"
fi
[[ "${state_base:-}" == "$want_sha" && "${state_patch:-}" == none && "${state_live:-}" == 0 ]] \
  || die "the slot runs base '${state_base:-?}' patch '${state_patch:-?}' with ${state_live:-?} live patches, not $want_sha alone: refused (ios-live up $want_sha)"
[[ "$app_commit" == "$want_sha" ]] \
  || die "the slot's app was built from '${app_commit:-unknown}', not $want_sha: refused (ios-live up $want_sha)"

# The recording starts, and says so, before the launch: a recording started after it missed the open (the bench starts
# at launch and simctl takes seconds to record; old's n500 clip at 69ac7ef7 began at the fling).
rec="$root/list-bench-rec"
if [[ "$video" == 1 ]]; then
  # A recorder an interrupted run left on this slot's phone holds it ("A recording is already in progress"), and the
  # spawn truncates the log only after it forks: both go first, so the wait below reads this recording's own words.
  # ([r]: the pattern must not match the shell that runs it.)
  recorder="$root/sims io cmux-ios-live-$slot [r]ecordVideo"
  on_host "pkill -INT -f $(printf '%q' "$recorder"); for i in \$(seq 1 20); do pgrep -f $(printf '%q' "$recorder") >/dev/null || break; sleep 1; done; rm -f ~/$rec.log ~/$rec.mov ~/$rec.mp4 ~/$rec.pid" >/dev/null 2>&1 || true
  detached "$rec.log" "echo \$\$ > ~/$rec.pid; exec xcrun simctl --set ~/$root/sims io cmux-ios-live-$slot recordVideo --codec h264 --force ~/$rec.mov" \
    || echo "list-bench-ios: the recording did not start" >&2
  recording=""
  for i in $(seq 1 30); do
    on_host "grep -q 'Recording started' ~/$rec.log" 2>/dev/null && { recording=1; break; }
    on_host "grep -q -e 'Error' -e 'already in progress' ~/$rec.log" 2>/dev/null && break
    sleep 1
  done
  [[ -n "$recording" ]] || die "the recording never started: a clip without the open is refused ($(on_host "tail -n 2 ~/$rec.log" 2>/dev/null | tr '\n' ' '))"
fi

launched=""
for try in 1 2 3; do
  detached "$root/logs/list-bench-launch.log" "$(hostsh "relaunch $(printf '%q' "$owner") -cmux-mobile-no-restore -cmux-mobile-fresh-group-folds -cmuxMobile.setupComplete YES -AppleLanguages '(en)' -AppleLocale en_US")" \
    && [[ "$(wait_rc "$root/logs/list-bench-launch.log" 600)" == 0 ]] && { launched=1; break; }
  echo "list-bench-ios: relaunch $try did not go through: $(on_host "tail -n 2 ~/$root/logs/list-bench-launch.log" 2>/dev/null | tr '\n' ' ')" >&2
  sleep 20
done
[[ -n "$launched" ]] || die "the relaunch failed on $host/$slot"

if [[ -n "$sample" ]]; then
  IFS=: read -r sphase ssecs sdelay <<<"$sample"
  [[ "$sphase" =~ ^[a-z-]+$ && "$ssecs" =~ ^[0-9]+$ && "${sdelay:-0}" =~ ^[0-9.]+$ ]] || die "--sample PHASE:SECONDS[:DELAY]"
  on_host "rm -f ~/$root/list-bench.sample.txt"
  # `launch`: from the app's launch, no mark waited for (`sample` takes a second or more to attach, and the open's
  # cold mount comes 1.6 s after the bench starts): the fixture's store write and the open in one sample.
  # `run`: from the bench's start mark (with `--phases stream,open` the stream finds no list for 5 s, and the sample
  # holds the open's cold mount alone, without the app's launch).
  trigger="LISTBENCH-PHASE $sphase start"; [[ "$sphase" != launch ]] || trigger=""; [[ "$sphase" != run ]] || trigger="run start"
  detached "$root/list-bench-sample.log" "for i in \$(seq 1 3000); do [ -z '$trigger' ] && break; f=\$($docs); [ -n \"\$f\" ] && grep -q '$trigger' \"\$f\" && break; sleep 0.2; done; sleep ${sdelay:-0}; pid=\$(pgrep -n -f 'slots/$slot/sims/.*/CmuxMobileApp.app/CmuxMobileApp'); echo pid \$pid; sample \$pid $ssecs 1 -mayDie -file ~/$root/list-bench.sample.txt" \
    || echo "list-bench-ios: the sampler did not start" >&2
fi

want="LISTBENCH-DONE"; [[ -z "$still" ]] || want="LISTBENCH-STILL"
echo "list-bench-ios: $name ($renderer) on $host/$slot; waiting for $want (at most ${timeout} s)" >&2
deadline=$(( $(date +%s) + timeout )); beat=$(( $(date +%s) + 240 )); lines=""; seen=0
while :; do
  sleep 5
  lines="$(on_host "f=\$($docs); [ -n \"\$f\" ] && cat \"\$f\"" 2>/dev/null || true)"
  count="$(printf '%s\n' "$lines" | grep -c '^LISTBENCH' || true)"
  if (( count > seen )); then printf '%s\n' "$lines" | grep '^LISTBENCH' | tail -n "$((count - seen))" | cut -c1-220 >&2; seen="$count"; fi
  grep -q "^$want" <<<"$lines" && break
  (( $(date +%s) < deadline )) || { echo "list-bench-ios: no $want in ${timeout} s" >&2; lines+=$'\nTIMEOUT'; break; }
  if (( $(date +%s) > beat )); then "$live" lease beat 120 >/dev/null 2>&1 || true; beat=$(( $(date +%s) + 240 )); fi
done

mkdir -p "$out"
printf '%s\n' "$lines" >"$out/$name.log"
# The app's own reading of what it ran with: a run at a Reduce Motion or text size it did not ask for is refused.
app_host="$(grep -m1 'LISTBENCH-HOST' "$out/$name.log" || true)"
app_reduce_motion="$(sed -n 's/.*reduceMotion=\([a-z]*\).*/\1/p' <<<"$app_host")"
app_content_size="$(sed -n 's/.*contentSize=\([A-Za-z]*\).*/\1/p' <<<"$app_host")"
app_refresh="$(sed -n 's/.*refreshHz=\([0-9]*\).*/\1/p' <<<"$app_host")"
on_host "f=\$($docs); [ -n \"\$f\" ] && cat \"\${f%.log}.jsonl\"" >"$out/$name.jsonl" 2>/dev/null || true
[[ -s "$out/$name.jsonl" ]] || rm -f "$out/$name.jsonl"
load_after="$(on_host 'sysctl -n vm.loadavg' 2>/dev/null | tr -d '{}' | xargs || true)"
printf '{"host": "%s", "slot": "%s", "sha": "%s", "appCommit": "%s", "contentSize": "%s", "reduceMotion": "%s", "appContentSize": "%s", "appReduceMotion": "%s", "displayHz": "%s", "loadBefore": "%s", "loadAfter": "%s"}\n' "$host" "$slot" "$want_sha" "$app_commit" "$content_size_read" "$reduce_motion" "$app_content_size" "$app_reduce_motion" "$app_refresh" "$load_before" "$load_after" >"$out/$name.host.json"
# An app with no LISTBENCH-HOST line said nothing of what it ran with: refused, as an app that said otherwise is.
[[ -n "$app_host" ]] || die "the app wrote no LISTBENCH-HOST line: refused ($out/$name.host.json)"
[[ "$app_reduce_motion" == "$reduce_motion" ]] || die "the app ran with Reduce Motion $app_reduce_motion, not $reduce_motion: refused ($out/$name.host.json)"
[[ "$app_content_size" == "$app_size" ]] || die "the app ran at $app_content_size, not $app_size: refused ($out/$name.host.json)"
"$live" shot "$out/$name.png" >/dev/null 2>&1 || echo "list-bench-ios: no screenshot came back" >&2
if [[ -n "$sample" ]]; then
  for i in $(seq 1 60); do on_host "test -s ~/$root/list-bench-sample.log.rc" 2>/dev/null && break; sleep 5; done
  on_host "cat ~/$root/list-bench.sample.txt" >"$out/$name.$sphase.sample.txt" 2>/dev/null || true
  [[ -s "$out/$name.$sphase.sample.txt" ]] || { rm -f "$out/$name.$sphase.sample.txt"; echo "list-bench-ios: no sample came back ($(on_host "cat ~/$root/list-bench-sample.log" 2>/dev/null | tail -n 3 | tr '\n' ' '))" >&2; }
fi
if [[ "$video" == 1 ]]; then
  on_host "kill -INT \$(cat ~/$rec.pid); for i in \$(seq 1 30); do kill -0 \$(cat ~/$rec.pid) 2>/dev/null || break; sleep 1; done; /opt/homebrew/bin/ffmpeg -y -loglevel error -i ~/$rec.mov -vf scale=590:-2,fps=60 -c:v libx264 -crf 26 -preset veryfast -an ~/$rec.mp4" >/dev/null 2>&1 || true
  size="$(on_host "stat -f %z ~/$rec.mp4 2>/dev/null" 2>/dev/null | tr -d '[:space:]' || true)"
  for try in 1 2 3 4; do
    on_host "cat ~/$rec.mp4" >"$out/$name.mp4" 2>/dev/null || true
    [[ -n "$size" && "$(stat -f %z "$out/$name.mp4" 2>/dev/null)" == "$size" ]] && break
    : >"$out/$name.mp4"
  done
  [[ -s "$out/$name.mp4" ]] || { rm -f "$out/$name.mp4"; echo "list-bench-ios: no recording came back" >&2; }
  on_host "rm -f ~/$rec.mov ~/$rec.mp4 ~/$rec.pid" >/dev/null 2>&1 || true
fi
"$live" lease beat 120 >/dev/null 2>&1 || true
echo "list-bench-ios: saved $out/$name.*" >&2
[[ "$lines" != *TIMEOUT ]] || exit 1
! grep -q '^LISTBENCH-ERROR' <<<"$lines" || { echo "list-bench-ios: the run reported an error" >&2; exit 1; }
