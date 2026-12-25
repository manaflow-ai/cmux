#!/bin/bash
# The agent chat perf bench: the in-app ChatScrollBench on a DEBUG or Demo build of the iPhone app, in a simulator
# device set of its own (never the default set, never a person's simulator), on a Mac that builds iOS (a fleet or
# ios-live host, never a person's Mac). It opens the stress Mac's acpmux-heavy chat and runs the passes; prints the
# CHATBENCH lines and leaves bench.json, bench.log, end.png (and rec.mp4 with --video) in --out. Judge it with
# gate.py (budgets.json). The device set is $CHAT_PERF_SIM_SET (default ~/Library/Caches/cmux-chat-perf/devset).
#
# run-bench.sh --app APP --out DIR [--device "iPhone 17 Pro"] [--look dark|light] [--passes LIST] [--history N]
#              [--profile acpmux|none] [--video] [--timeout S] [--env KEY=VALUE]... [--reduce-motion]
set -euo pipefail
set_dir=${CHAT_PERF_SIM_SET:-$HOME/Library/Caches/cmux-chat-perf/devset}
app=""; out=""; device="iPhone 17 Pro"; look=dark; passes="open,expand,keyboard,idle,stream,giantstream"
history=2000; profile=acpmux; video=0; timeout=900; extra=(); reduce=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) app="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    --device) device="$2"; shift 2 ;;
    --look) look="$2"; shift 2 ;;
    --passes) passes="$2"; shift 2 ;;
    --history) history="$2"; shift 2 ;;
    --profile) profile="$2"; shift 2 ;;
    --video) video=1; shift ;;
    --reduce-motion) reduce=1; shift ;;
    --timeout) timeout="$2"; shift 2 ;;
    --env) extra+=("$2"); shift 2 ;;
    *) echo "run-bench: unknown $1" >&2; exit 2 ;;
  esac
done
[[ -d "$app" && -n "$out" ]] || { echo "run-bench: --app APP --out DIR" >&2; exit 2; }
mkdir -p "$out" "$set_dir"
sim() { xcrun simctl --set "$set_dir" "$@"; }
bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")
name="perf-$(echo "$device" | tr -c 'A-Za-z0-9\n' '-')"
udid=$(sim list devices -j | python3 -I -c 'import json,sys
d=json.load(sys.stdin)["devices"]
n=sys.argv[1]
print(next((x["udid"] for r in d.values() for x in r if x["name"]==n and x.get("isAvailable",True)),""))' "$name")
if [[ -z "$udid" ]]; then
  type_id=$(xcrun simctl list devicetypes -j | python3 -I -c 'import json,sys
n=sys.argv[1]
print(next(t["identifier"] for t in json.load(sys.stdin)["devicetypes"] if t["name"]==n))' "$device")
  runtime=$(xcrun simctl list runtimes -j | python3 -I -c 'import json,sys
r=[x for x in json.load(sys.stdin)["runtimes"] if x["platform"]=="iOS" and x["isAvailable"]]
print(sorted(r,key=lambda x:x["version"])[-1]["identifier"])')
  udid=$(sim create "$name" "$type_id" "$runtime")
fi
state=$(sim list devices -j | python3 -I -c 'import json,sys
u=sys.argv[1]
print(next(x["state"] for r in json.load(sys.stdin)["devices"].values() for x in r if x["udid"]==u))' "$udid")
if [[ "$state" != Booted ]]; then sim boot "$udid"; fi
sim bootstatus "$udid" -b >/dev/null
sim spawn "$udid" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true >/dev/null 2>&1 || true
sim spawn "$udid" defaults write com.apple.Accessibility ReduceMotionEnabled -bool $([[ $reduce == 1 ]] && echo true || echo false) >/dev/null 2>&1 || true
sim spawn "$udid" defaults write com.apple.UIKit UIAnimationDragCoefficient -float 1 >/dev/null 2>&1 || true
sim ui "$udid" appearance "$look" >/dev/null 2>&1 || true
sim terminate "$udid" "$bundle" >/dev/null 2>&1 || true
sim install "$udid" "$app"
data=$(sim get_app_container "$udid" "$bundle" data)
rm -f "$data/Documents/chat-bench.log" "$data/Documents/chat-bench.json"
envs=(SIMCTL_CHILD_CMUX_MOBILE_MOCK_AUTH=1 SIMCTL_CHILD_CMUX_MOBILE_STRESS_MOCK=3 SIMCTL_CHILD_CMUX_MOBILE_STRESS_MOCK_RATE=0
      SIMCTL_CHILD_CMUX_MOBILE_STRESS_HISTORY=$history SIMCTL_CHILD_CMUX_MOBILE_STRESS_STREAM=0 SIMCTL_CHILD_CMUX_MOBILE_CHAT_BENCH=1
      SIMCTL_CHILD_CMUX_MOBILE_CHAT_BENCH_PASSES=$passes SIMCTL_CHILD_CMUX_MOBILE_CHAT_BENCH_EDGE_S=30)
[[ "$profile" == none ]] || envs+=(SIMCTL_CHILD_CMUX_MOBILE_STRESS_PROFILE=$profile)
for e in ${extra[@]+"${extra[@]}"}; do envs+=("SIMCTL_CHILD_$e"); done
rec_pid=""
if [[ $video == 1 ]]; then
  rm -f "$out/rec.mov"
  xcrun simctl --set "$set_dir" io "$udid" recordVideo --codec h264 --force "$out/rec.mov" >"$out/rec.log" 2>&1 &
  xcrun_pid=$!
  sleep 1
  # simctl itself (xcrun runs it as a child): the interrupt that closes the file goes to it. Found by
  # its parent, the xcrun just started, never by a name pattern (the fleet rule lints).
  # None when xcrun ran simctl in its own process (no child): pgrep's miss must not end the run (pipefail).
  rec_pid=$(pgrep -P "$xcrun_pid" | tail -1 || true)
  [[ -n "$rec_pid" ]] || rec_pid=$xcrun_pid
fi
t0=$(date +%s)
launched=$(env "${envs[@]}" xcrun simctl --set "$set_dir" launch "$udid" "$bundle" -cmux-mobile-no-restore -cmuxMobile.setupComplete YES \
  -AppleLanguages '(en)' -AppleLocale en_US)
pid=${launched##*: }
echo "run-bench: launched $bundle on $device ($udid), $look, passes $passes, history $history, profile $profile" >&2
seen=0; result=timeout
while (( $(date +%s) - t0 < timeout )); do
  sleep 5
  f="$data/Documents/chat-bench.log"
  [[ -f "$f" ]] || continue
  n=$(grep -c '^CHATBENCH' "$f" || true)
  if (( n > seen )); then grep '^CHATBENCH' "$f" | tail -n $((n - seen)) | cut -c1-400 >&2; seen=$n; fi
  if grep -q '^CHATBENCH done' "$f"; then result=done; break; fi
  if ! kill -0 "$pid" 2>/dev/null; then sleep 2; grep -q '^CHATBENCH done' "$f" && { result=done; break; }; result=crashed; break; fi
done
sim io "$udid" screenshot "$out/end.png" >/dev/null 2>&1 || true
if [[ -n "$rec_pid" ]]; then
  kill -INT "$rec_pid" 2>/dev/null || true
  for _ in $(seq 60); do kill -0 "$rec_pid" 2>/dev/null || break; sleep 1; done
fi
wait 2>/dev/null || true
cp "$data/Documents/chat-bench.log" "$out/bench.log" 2>/dev/null || true
cp "$data/Documents/chat-bench.json" "$out/bench.json" 2>/dev/null || true
sim terminate "$udid" "$bundle" >/dev/null 2>&1 || true
if [[ -s "$out/rec.mov" ]] && command -v ffmpeg >/dev/null; then
  ffmpeg -loglevel error -y -i "$out/rec.mov" -vf "scale=540:-2,fps=30" -c:v libx264 -preset veryfast -crf 28 -an "$out/rec.mp4" && rm -f "$out/rec.mov"
fi
# crash logs of this run, if any
find "$HOME/Library/Logs/DiagnosticReports" -name 'CmuxMobileApp*' -newer "$out/end.png" -o -name 'CmuxMobileApp*' -mmin -$(( (timeout/60)+2 )) 2>/dev/null | head -3 | while read -r c; do cp "$c" "$out/" ; done
echo "run-bench: $result in $(( $(date +%s) - t0 )) s -> $out" >&2
[[ $result == done ]]
