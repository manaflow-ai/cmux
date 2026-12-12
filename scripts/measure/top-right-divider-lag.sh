#!/usr/bin/env bash
# Fleet entry for the top right buttons' divider-drag lag (Leo 2026-12-08: "swift on the top right buttons in new
# tab/agent chat ... this is mostly in relation to me wanting to get them to resize and move faster and be more
# responsive when i move the dividers"): builds a tagged DEBUG app at each arm's commit (app-at-commit.sh), compiles
# the frame analyzer, then runs scripts/cmux-next/top-right-divider-lag.py against each arm, A B / B A, one launch per
# round. Per arm and round it prints one TRDL-RESULT line: frame timing of a 60 Hz divider drag (debug.frames,
# debug.hangs, debug.main_cpu) and the trailing button's lag behind the divider in every recorded frame.
#
#   cmux-ci run --class exclusive --measurement --label measure --display --script scripts/measure/top-right-divider-lag.sh \
#     --ref <sha with this script> --artifact artifacts/top-right-divider-lag --arg=--arm=base@<sha> --arg=--arm=head@<sha> \
#     [--arg=rounds=2]
#
# Output in artifacts/top-right-divider-lag/<arm>-r<round>/: result.json, frames/ (every display frame of the
# recorded drag, JPEG) and app.log. Judges nothing: compare the arms' numbers.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
. scripts/measure/app-at-commit.sh
out="$(mktemp -d)"
trap 'measure_remove_scratch "$out"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

arms=() rounds=2
for arg in "$@"; do
  case "$arg" in
    --arm=*) arms+=("${arg#--arm=}") ;;
    rounds=*) rounds="${arg#rounds=}" ;;
    *) echo "top-right-divider-lag: unknown argument $arg" >&2; exit 2 ;;
  esac
done
[[ ${#arms[@]} -gt 0 ]] || { echo "top-right-divider-lag: pass --arm=NAME@SHA at least once" >&2; exit 2; }

art="$PWD/artifacts/top-right-divider-lag"
mkdir -p "$art"
xcrun swiftc -O scripts/cmux-next/top-right-divider-lag-frames.swift -o "$out/analyzer" 2> "$out/analyzer.err" \
  || { echo "TRDL-FAIL analyzer did not compile: $(head -c 300 "$out/analyzer.err")"; exit 1; }

names=() apps=()
for arm in ${arms[@]+"${arms[@]}"}; do
  name="${arm%%@*}" sha="${arm#*@}"
  app="$(measure_app_at_commit "$sha" "trdl-$name" "$out/at-$name")" || { echo "TRDL-FAIL $name build at $sha"; exit 1; }
  echo "TRDL-BUILT $name $sha $app"
  names+=("$name") apps+=("$app")
done

status=0
run() { # INDEX ROUND
  local name="${names[$1]}" dir="$art/${names[$1]}-r$2"
  echo "== $name round $2"
  if ! GITHUB_WORKSPACE="$PWD" scripts/ci/frame-pacing/console-session.sh \
      python3 -I "$PWD/scripts/cmux-next/top-right-divider-lag.py" --app "${apps[$1]}" --tag "trdl-$name" --arm "$name" \
      --out "$dir" --analyzer "$out/analyzer" > "$dir.log" 2>&1; then
    echo "TRDL-FAIL $name round $2"; status=1
  fi
  grep '^TRDL-' "$dir.log" || tail -n 30 "$dir.log"
}
for ((round = 1; round <= rounds; round++)); do
  if ((round % 2)); then
    for i in "${!names[@]}"; do run "$i" "$round"; done
  else
    for ((i = ${#names[@]} - 1; i >= 0; i--)); do run "$i" "$round"; done
  fi
done
exit "$status"
