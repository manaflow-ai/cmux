#!/usr/bin/env bash
# Fleet entry for the Restart to Update hand-off bench (RFD 0082 path 1): builds a tagged Debug cmux-next app at this
# checkout, then runs scripts/cmux-next/update-handoff-bench.py against it, the plain quit-then-relaunch arm
# (CMUX_NEXT_UPDATE_HANDOFF=0) and the hand-off arm interleaved, same build, same worker. It launches an app and reads
# the window list, so it runs alone on a display worker:
#   cmux-ci run --class exclusive --measurement --label measure --display --script scripts/measure/update-handoff.sh \
#     --ref <sha> --artifact artifacts/update-handoff/report.json [--arg=--rounds=5] [--arg=--shots]
# --arg=--shots also packs screencapture frames of each arm's first relaunch into artifacts/update-handoff/shots.tar.gz.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
git submodule update --init --depth 1 ghostty ghostty-next >/dev/null
tag="${UPDATE_HANDOFF_TAG:-uhandoff}"
out="$(pwd)/artifacts/update-handoff"
mkdir -p "$out"
bench_args=() shots=0
for arg in "$@"; do
  case "$arg" in
    --rounds=*|--seconds=*) bench_args+=("$arg") ;;
    --shots) shots=1; bench_args+=(--shots) ;;
    *) echo "update-handoff.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
echo "UPDATE-HANDOFF-MACHINE sha=$(git rev-parse HEAD) model=$(sysctl -n hw.model) cores=$(sysctl -n hw.ncpu) macos=$(sw_vers -productVersion)"
CMUX_DEV_BACKEND_MODE=local ./scripts/reload.sh --tag "$tag" 2>&1 | tee "$out/reload.log" || { tail -n 80 "$out/reload.log"; exit 1; }
app="$(sed -n '/^App path:/{n;s/^ *//;p;}' "$out/reload.log" | tail -n 1)"
if [[ -z "$app" || ! -d "$app" ]]; then
  echo "update-handoff: the tagged reload printed no app path" >&2
  tail -n 80 "$out/reload.log" >&2
  exit 1
fi
status=0
python3 -u scripts/cmux-next/update-handoff-bench.py --app "$app" --out "$out" ${bench_args[@]+"${bench_args[@]}"} 2>&1 | tee "$out/bench.log" || status=${PIPESTATUS[0]}
if [[ "$shots" == 1 ]]; then
  (cd "$out" && tar -czf shots.tar.gz report.json shots-*) || true
fi
exit "$status"
