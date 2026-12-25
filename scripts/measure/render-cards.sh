#!/usr/bin/env bash
# Fleet entry for render-cards-bench.py: a chat of 60+ live render cards (busy pages: an animation frame loop and an
# interval timer each) in up to three cmux-next builds side by side on one Mac, idle and under CPU load: cold open,
# restore after relaunch, scroll frame times, typing latency, footprint, CEF renderers, idle CPU and wakeups, and the
# live iframes in the pane. Leo, 2026-12-17, of cmux#86407: "this one i just want to make sure that it doesnt slow down
# the app!!!". Each arm is built at its own commit (scripts/measure/app-at-commit.sh, bench configuration: Release with
# the debug.* control methods) and measured by this checkout's bench, so every arm runs the same harness:
#   cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/render-cards.sh \
#     --ref <this script's sha> --arg=base=<sha> --arg=pr=<sha> [--arg=fix=<sha>] [--arg=rounds=3] \
#     [--arg=renders=64] [--arg=idle_s=30] --artifact artifacts/render-cards.tgz --timeout 10800
# Output: the RENDER-CARDS-TABLE (markdown, median per arm with each round's value) in the log, and
# artifacts/render-cards.tgz (report.json with every round's readings, table.md, one pane snapshot per arm).
# Exit: the bench's (0 every round measured, 1 a round failed), or the failing build's.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
. scripts/measure/require-chromium.sh
. scripts/measure/app-at-commit.sh
labels=() shas=() rounds=3 renders=64 idle_s=30 turns=24
for arg in "$@"; do
  case "$arg" in
    base=* | pr=* | fix=*) labels+=("${arg%%=*}"); shas+=("${arg#*=}") ;;
    rounds=*) rounds="${arg#rounds=}" ;;
    renders=*) renders="${arg#renders=}" ;;
    turns=*) turns="${arg#turns=}" ;;
    idle_s=*) idle_s="${arg#idle_s=}" ;;
    *) echo "render-cards.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
(( ${#labels[@]} >= 1 )) || { echo "render-cards.sh: give base=SHA pr=SHA [fix=SHA]" >&2; exit 2; }
for n in "$rounds" "$renders" "$turns" "$idle_s"; do
  [[ "$n" =~ ^[0-9]+$ ]] || { echo "render-cards.sh: $n is not a whole number" >&2; exit 2; }
done
out="$(mktemp -d)"
trap 'measure_remove_scratch "$out"' EXIT
git submodule update --init --depth 1 ghostty ghostty-next >/dev/null
echo "RENDER-CARDS-MACHINE host=$(hostname -s) chip=\"$(sysctl -n machdep.cpu.brand_string)\" ncpu=$(sysctl -n hw.ncpu) macos=$(sw_vers -productVersion) harness=$(git rev-parse HEAD) load=\"$(uptime | sed 's/.*load averages*: //')\""
arms=()
for i in "${!labels[@]}"; do
  label="${labels[$i]}" sha="${shas[$i]}"
  [[ "$sha" =~ ^[0-9a-f]{7,40}$ ]] || { echo "render-cards.sh: $label=$sha is not a commit" >&2; exit 2; }
  echo "render-cards: building $label at $sha"
  status=0
  app="$(CMUX_NEXT_REQUIRE_CEF=1 measure_app_at_commit "$sha" "rc$label" "$out/$label" --config bench --native-arch)" || status=$?
  if [[ "$status" -ne 0 ]]; then
    measure_chromium_failure render-cards "$out/$label.reload.log" || true
    exit "$status"
  fi
  echo "RENDER-CARDS-ARM $label $(git rev-parse "$sha^{commit}") $app"
  arms+=(--arm "$label=$app")
done
mkdir -p artifacts/render-cards
status=0
python3 scripts/cmux-next/render-cards-bench.py ${arms[@]+"${arms[@]}"} --rounds "$rounds" --renders "$renders" --turns "$turns" \
  --idle-s "$idle_s" --json artifacts/render-cards/report.json --md artifacts/render-cards/table.md \
  --shots artifacts/render-cards || status=$?
tar czf artifacts/render-cards.tgz -C artifacts render-cards
exit "$status"
