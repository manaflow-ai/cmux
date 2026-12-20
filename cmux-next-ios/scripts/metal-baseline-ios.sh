#!/usr/bin/env bash
# The old-vs-Metal transcript baseline on the iPhone app (DEBUG and Demo builds): each shared transcript fixture
# (Packages/Shared/CmuxMetalTranscript/Fixtures/transcript_fixtures.py) opened as the stress chat on the ios-live slot
# you hold, and the scroll bench's fixture passes run in it (`fixfling`: flings to the chat's first turn and back;
# `fixstream`: the `stream` fixture appended to a new answer at 30 pieces a second and as fast as the stress Mac
# sends, the reader at the newest row and two screens up).
#
# Usage: metal-baseline-ios.sh [--appearance dark|light] [--video] FIXTURE[:PASSES]...
#   FIXTURE is a fixture file name on the slot's host under ~/metal-fixtures (made by `--make`), without .jsonl.
#   metal-baseline-ios.sh --make           write every fixture on the slot's host (python3, no build)
#   metal-baseline-ios.sh mixed-1k mixed-10k stream-on-mixed-1k:fixstream
# A fixture named stream-on-BASE opens BASE and streams the `stream` fixture into it.
# Output: artifacts/metal-baseline/<fixture>-<appearance>.{json,log,png[,mp4]} (chat-scroll-bench.sh's files).
# Where time goes: copy metal-baseline-sample-on-host.sh to the slot's host and start it there (it waits for the run's
# start line, then samples the app) just before a run; fold its output with metal_baseline_sample_summary.py. xctrace
# --attach cannot find a slot's app over ssh, and --all-processes leaves the simulator app's frames unsymbolicated.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
top="$(git -C "$here" rev-parse --show-toplevel)"
live="$top/scripts/ios-live/ios-live"
die() { echo "metal-baseline-ios: $*" >&2; exit 1; }

appearance=dark; video=(); make=0; runs=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --appearance) appearance="${2:?}"; shift 2 ;;
    --video) video=(--video); shift ;;
    --make) make=1; shift ;;
    *) runs+=("$1"); shift ;;
  esac
done
[[ "$appearance" == dark || "$appearance" == light ]] || die "--appearance dark|light"

owner="$("$live" whoami)"
held="${XDG_CACHE_HOME:-$HOME/.cache}/ios-live/held-$(printf '%s' "$owner" | tr -c 'A-Za-z0-9._-' '_')"
[[ -s "$held" ]] || die "no slot held: scripts/ios-live/ios-live lease take 120"
read -r host slot <"$held"
on_host() {
  local flag=()
  [[ ",aws-m4pro-1,cmux10s-mac-mini,cmux11s-mac-mini," != *",$host,"* ]] || flag=(--for-pool tip-preview)
  REACH_AUTO_LEASE=0 reach ${flag[@]+"${flag[@]}"} "$host" "$@"
}

if [[ "$make" == 1 ]]; then
  on_host "mkdir -p ~/metal-fixtures && cat > ~/metal-fixtures/transcript_fixtures.py" \
    <"$top/Packages/Shared/CmuxMetalTranscript/Fixtures/transcript_fixtures.py"
  on_host 'cd ~/metal-fixtures && for s in mixed-1k mixed-10k mixed-100k diff-huge code-huge stream; do python3 -I transcript_fixtures.py $s > $s.jsonl; done
    python3 -I transcript_fixtures.py markdown-huge --size 10000000 > markdown-huge-10mb.jsonl
    python3 -I transcript_fixtures.py markdown-huge > markdown-huge.jsonl; ls -l'
fi

home="$(on_host 'printf %s "$HOME"')"
on_host "xcrun simctl --set ~/ios-live/slots/$slot/sims ui cmux-ios-live-$slot appearance $appearance" \
  || echo "metal-baseline-ios: could not set the appearance" >&2
out="$top/artifacts/metal-baseline"; mkdir -p "$out"
for run in ${runs[@]+"${runs[@]}"}; do
  fixture="${run%%:*}"; passes=fixfling; [[ "$run" != *:* ]] || passes="${run#*:}"
  base="$fixture"; [[ "$fixture" != stream-on-* ]] || base="${fixture#stream-on-}"
  echo "metal-baseline-ios: $fixture ($passes, $appearance) on $host/$slot" >&2
  load_before="$(on_host 'sysctl -n vm.loadavg' 2>/dev/null | tr -d '{}' | xargs || true)"
  before="$(ls -t "$top/artifacts/chat-bench/"*Z.log 2>/dev/null | head -n 1 || true)"
  "$here/chat-scroll-bench.sh" --no-swap --history 2 --timeout "${METAL_BASELINE_TIMEOUT:-1500}" ${video[@]+"${video[@]}"} \
    --env "CMUX_MOBILE_STRESS_FIXTURE=$home/metal-fixtures/$base.jsonl" \
    --env "CMUX_MOBILE_STRESS_FIXTURE_STREAM=$home/metal-fixtures/stream.jsonl" \
    --env "CMUX_MOBILE_CHAT_BENCH_PASSES=$passes" --env "CMUX_MOBILE_CHAT_BENCH_EDGE_S=${METAL_BASELINE_EDGE_S:-45}" \
    --env "CMUX_MOBILE_CHAT_BENCH_LOAD_S=${METAL_BASELINE_LOAD_S:-900}" >/dev/null || echo "metal-baseline-ios: $fixture ended with an error" >&2
  after="$(ls -t "$top/artifacts/chat-bench/"*Z.log 2>/dev/null | head -n 1 || true)"
  load_after="$(on_host 'sysctl -n vm.loadavg' 2>/dev/null | tr -d '{}' | xargs || true)"
  [[ -n "$after" && "$after" != "$before" ]] || { echo "metal-baseline-ios: $fixture left no result" >&2; continue; }
  stamp="${after%.log}"  # <stamp>.log, not the --video run's <stamp>.video.log
  for ext in log json png mp4; do [[ ! -e "$stamp.$ext" ]] || cp "$stamp.$ext" "$out/$fixture-$appearance.$ext"; done
  # The host's load around the run: a fleet Mac is shared, and its frame times follow its load.
  printf '{"host": "%s", "slot": "%s", "loadBefore": "%s", "loadAfter": "%s"}\n' "$host" "$slot" "$load_before" "$load_after" \
    >"$out/$fixture-$appearance.host.json"
  echo "metal-baseline-ios: $fixture -> $out/$fixture-$appearance.*" >&2
done
