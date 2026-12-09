#!/usr/bin/env bash
# Fleet entry for the relaunch-after-update shift bench: builds a tagged cmux-next app at this checkout (Debug by
# default: the launch recorder and debug.* commands; --config=bench for Release optimization with them kept), then runs
# scripts/cmux-next/relaunch-shift-bench.py against it: a seeded session (windows, split workspaces, tabs, terminals,
# web pages, agent chats) relaunched through the updater's relaunch path, every window recorded from its first frame,
# and what moved, flashed or filled in after it counted (launch_shift.py). It launches an app and reads its frames, so
# it runs alone on a display worker:
#   cmux-ci run --class exclusive --measurement --label measure --display --script scripts/measure/relaunch-shift.sh \
#     --ref <sha> --artifact artifacts/relaunch-shift/report.json [--arg=--rounds=3] [--arg=--seconds=8] [--arg=--config=bench]
# --arg=--frames also packs every relaunch's recorded frames (a JPEG per display frame, frames.json, launch-shift-N.json)
# into artifacts/relaunch-shift/frames.tar.gz, for a before/after frame capture (--artifact that file instead).
# --arg=--sample (measurement only): every app process the bench starts is sampled with `sample` from the moment it
# appears, for RELAUNCH_SHIFT_SAMPLE_SECONDS (default 8) at 1 ms, into artifacts/relaunch-shift/samples/, packed into
# frames.tar.gz with --frames. It names what holds the main thread during a relaunch's frame gap (ask-f9684bc5a1:
# no frame for ~540 ms right after the launch hold's release). Sampling slows the app, so its gaps are not a baseline.
# The log prints the table between RELAUNCH-SHIFT-TABLE-BEGIN and -END, the medians as RELAUNCH-SHIFT {json}, and the
# headline first: PERCEIVED settled_match_ms=... shift_score=... tti_ms=... first_frame_is_final=... (launch_shift.py).
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
# A step's checkout has empty submodules: reload.sh needs Ghostty's headers and ghostty-next for the bundled cmux-tui.
git submodule update --init --depth 1 ghostty ghostty-next >/dev/null
tag="${RELAUNCH_SHIFT_TAG:-rshift}"  # relaunch-shift-ab.sh gives each arm its own tag
out="$(pwd)/artifacts/relaunch-shift"
mkdir -p "$out"
reload_config=() bench_args=() frames=0 sample=0
for arg in "$@"; do
  case "$arg" in
    --config=*) reload_config=(--config "${arg#--config=}") ;;
    --rounds=*|--seconds=*|--skip=*|--variants=*) bench_args+=("$arg") ;;
    --frames) frames=1 ;;
    --sample) sample=1 ;;
    *) echo "relaunch-shift.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
echo "RELAUNCH-SHIFT-MACHINE sha=$(git rev-parse HEAD) model=$(sysctl -n hw.model) cores=$(sysctl -n hw.ncpu) macos=$(sw_vers -productVersion) load=\"$(uptime | sed 's/.*load averages*: //')\""
# >>> follow-log (copied from split-spring.sh, whose test runs these two)
# follow_log FILE: prints FILE's lines as they come, each prefixed "reload-log: ", from a `tail` this script starts
# (its PID in follow_pid). FILE starts empty, so only this run's lines show.
follow_log() {
  : > "$1" 2>/dev/null || true
  tail -n +1 -F "$1" 2>/dev/null > >(awk '{ print "reload-log: " $0; fflush() }') &
  follow_pid=$!
}
# unfollow_log: ends the `tail` follow_log started, by its own PID; its awk ends with it.
unfollow_log() {
  if [[ -n "${follow_pid:-}" ]]; then
    kill "$follow_pid" 2>/dev/null || true
    wait "$follow_pid" 2>/dev/null || true
  fi
  follow_pid=""
}
# <<< follow-log
# The build and the bench stream to the step log as they go: the controller stops a measurement whose log is silent
# for 45 min (CMUX_CI_MEASURE_SILENT_MAX), and a cold Debug build on a light mini takes about that long. reload.sh
# prints its pre-build steps but keeps xcodebuild's output in its own log (scripts/lib/reload-log-path.sh), so that log is followed too,
# as split-spring.sh does. 2026-11-04: two relaunch-shift steps on a light mini were stopped as "hung" right after the
# MACHINE line while reload.sh was still compiling (one build log ended 43 s before the stop). The EXIT trap ends the
# follower when a signal ends the script while reload.sh runs.
# The bench relaunches the app and reads its windows; it never runs Ghostty's CLI helper (bin/ghostty), so the build
# bundles reload.sh's stub for it instead of a zig build. In a measurement's own hidden user that zig build stopped every
# relaunch-shift base at `compile exe ghostty` with "error: AccessDenied" (2026-12-09, cmux9s and cmux-austin-mini-0),
# while the app it measures built. A caller's own CMUX_SKIP_ZIG_BUILD wins.
export CMUX_SKIP_ZIG_BUILD="${CMUX_SKIP_ZIG_BUILD:-1}"
follow_log "$(./scripts/lib/reload-log-path.sh "$tag")"
trap 'unfollow_log' EXIT
CMUX_DEV_BACKEND_MODE=local ./scripts/reload.sh --tag "$tag" ${reload_config[@]+"${reload_config[@]}"} 2>&1 | tee "$out/reload.log" || { unfollow_log; tail -n 80 "$out/reload.log"; exit 1; }
unfollow_log
trap - EXIT
app="$(sed -n '/^App path:/{n;s/^ *//;p;}' "$out/reload.log" | tail -n 1)"
if [[ -z "$app" || ! -d "$app" ]]; then
  echo "relaunch-shift: the tagged reload printed no app path" >&2
  grep -E "error:|BUILD FAILED" "$out/reload.log" | head -n 60 >&2 || true
  exit 1
fi
# sample_app_processes APP DIR: until killed, starts one `sample` per new process of APP's main executable, the moment
# it appears (polled every 50 ms), each into DIR/sample-PID.txt. Its PID is in sampler_pid.
sample_app_processes() {
  local exe seen=" " pid
  exe="$1/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$1/Contents/Info.plist")"
  mkdir -p "$2"
  while :; do
    for pid in $(ps -axo pid=,command= | awk -v exe="$exe" 'index($0, exe) { sub(/^ */, ""); split($0, f, " "); print f[1] }'); do
      [[ "$seen" == *" $pid "* ]] && continue
      seen+="$pid "
      echo "relaunch-shift: sampling app pid $pid at $(date +%s.%N | cut -c1-14)" >> "$2/samplers.log"
      sample "$pid" "${RELAUNCH_SHIFT_SAMPLE_SECONDS:-8}" 1 -mayDie -file "$2/sample-$pid.txt" >> "$2/samplers.log" 2>&1 &
    done
    sleep 0.05
  done
}
sampler_pid=""
if [[ "$sample" == 1 ]]; then
  sample_app_processes "$app" "$out/samples" &
  sampler_pid=$!
fi
status=0
python3 -u scripts/cmux-next/relaunch-shift-bench.py --app "$app" --out "$out" ${bench_args[@]+"${bench_args[@]}"} 2>&1 | tee "$out/bench.log" || status=${PIPESTATUS[0]}
if [[ -n "$sampler_pid" ]]; then
  kill "$sampler_pid" 2>/dev/null || true
  wait "$sampler_pid" 2>/dev/null || true
  echo "RELAUNCH-SHIFT-SAMPLES $(ls "$out/samples" | grep -c '^sample-')"
fi
tail -n 120 "$out/journey/journey.log" 2>/dev/null || true
echo "RELAUNCH-SHIFT-TABLE-BEGIN"
cat "$out/report.md" 2>/dev/null || tail -n 60 "$out/bench.log"
echo "RELAUNCH-SHIFT-TABLE-END"
grep -E "^PERCEIVED |^RELAUNCH-SHIFT |LAUNCH-SHIFT " "$out/bench.log" || true
if [[ "$frames" == 1 ]]; then
  (cd "$out" && tar -czf frames.tar.gz report.json report.md journey/launch-frames journey/launch-shift-*.json $([[ "$sample" == 1 ]] && echo samples)) || true
  echo "RELAUNCH-SHIFT-FRAMES $(du -h "$out/frames.tar.gz" 2>/dev/null | cut -f1)"
fi
exit "$status"
