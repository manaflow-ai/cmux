#!/usr/bin/env bash
# Main-thread stalls and frame times while a Finder-style file drag sweeps a cmux NEXT window with 1, 4, 8 or a mix
# of terminal / browser / agent chat panes (Leo 2026-11-29: "btw i feel like the attachments when i drag and drop
# from finder down to cmux it causes a bunch of lag when i have multiple panes open"). Builds a bench app at each
# arm's commit (app-at-commit.sh), compiles scripts/measure/drag-lag-sweep.swift (a real NSDraggingSession with a
# file's public.file-url, moved by CGEvents, ended over its own window so nothing drops), then runs
# scripts/measure/drag-lag.py against each arm in turn, A B / B A, one launch per round:
#
#   cmux-ci run --class exclusive --measurement --label measure --label gui-session-v1 --display \
#     --script scripts/measure/drag-lag.sh --ref <sha with this script> --artifact artifacts/drag-lag \
#     --arg=--arm=base@<sha> --arg=--arm=head@<sha> [--arg=rounds=2] [--arg=--layouts=n1,n4,n6,n8,mixed,c1,c4,c6,c8]
#
# By hand on a leased GUI Mac: the same line with `bash scripts/measure/drag-lag.sh --arm=... --arm=...`.
# Output in artifacts/drag-lag/<arm>-r<round>/: results.json (per layout: debug.hangs stalls, debug.frames,
# debug.main_cpu per drag sweep, and a hover control on the same path), sample-<layout>.txt (/usr/bin/sample of the
# app across the layout's sweeps; its main-thread hot paths are printed) and sweep-<layout>.mov from round 1.
# c1/c4/c6/c8: the n1/n4/n6/n8 grid plus an agent chat in the focused pane; the sweep rides the chat composer band
# (an attachment drop target), and results add page_cpu_ms (the chat WebContent process) and per-move stall.
# Judges nothing: compare the arms' numbers.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
. scripts/measure/app-at-commit.sh
out="$(mktemp -d)"
trap 'measure_remove_scratch "$out"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

arms=() rounds=2 bench_args=()
for arg in "$@"; do
  case "$arg" in
    --arm=*) arms+=("${arg#--arm=}") ;;
    rounds=*) rounds="${arg#rounds=}" ;;
    *) bench_args+=("${arg}") ;;
  esac
done
[[ ${#arms[@]} -gt 0 ]] || { echo "drag-lag: pass --arm=NAME@SHA at least once" >&2; exit 2; }

art="$PWD/artifacts/drag-lag"
mkdir -p "$art"
xcrun swiftc -O scripts/measure/drag-lag-sweep.swift -o "$out/drag-sweep" 2> "$out/sweep.err" \
  || { echo "DRAG-LAG-FAIL drag-sweep did not compile: $(head -c 300 "$out/sweep.err")"; exit 1; }

names=() apps=()
for arm in ${arms[@]+"${arms[@]}"}; do
  name="${arm%%@*}" sha="${arm#*@}"
  app="$(measure_app_at_commit "$sha" "ddlag-$name" "$out/at-$name" --config bench)" \
    || { echo "DRAG-LAG-FAIL $name build at $sha"; exit 1; }
  echo "DRAG-LAG-BUILT $name $sha $app"
  names+=("$name") apps+=("$app")
done

status=0
run() { # INDEX ROUND
  local name="${names[$1]}" dir="$art/${names[$1]}-r$2" video=()
  [[ "$2" == 1 ]] && video=(--video)
  echo "== $name round $2"
  if ! GITHUB_WORKSPACE="$PWD" scripts/ci/frame-pacing/console-session.sh \
      python3 -I "$PWD/scripts/measure/drag-lag.py" --app "${apps[$1]}" --scripts "$PWD/scripts/cmux-next" \
      --helper "$out/drag-sweep" --out "$dir" --hover-control ${video[@]+"${video[@]}"} \
      ${bench_args[@]+"${bench_args[@]}"} > "$dir.log" 2>&1; then
    echo "DRAG-LAG-FAIL $name round $2"; status=1
  fi
  cat "$dir.log"
}
for ((round = 1; round <= rounds; round++)); do
  if ((round % 2)); then
    for i in "${!names[@]}"; do run "$i" "$round"; done
  else
    for ((i = ${#names[@]} - 1; i >= 0; i--)); do run "$i" "$round"; done
  fi
done
exit "$status"
