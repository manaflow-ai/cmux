#!/usr/bin/env bash
# First live code build, cold against seeded, on one fleet Mac (scripts/live-code/seed.sh):
#   seed   : seed.sh build HEAD, the seed job: a cold build in a recorded DerivedData, pruned and kept
#   cold   : build.sh into a fresh DerivedData with CMUX_LIVE_CODE_SEED=0
#   seeded : build.sh into another fresh DerivedData; it restores the seed of HEAD first
# The seeded build restores into a different DerivedData path than the seed was built in, so a path the
# build state depends on shows as a slower seeded build. result.txt in OUT has the seconds of each.
#   scripts/measure/live-code-seed-delta.sh OUT
set -uo pipefail
out="$(mkdir -p "${1:?usage: live-code-seed-delta.sh OUT}" && cd "$1" && pwd)"
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
# The builds go to log files; measure_quiet prints a line every 5 min so the fleet does not stop the step as
# silent (CMUX_CI_MEASURE_SILENT_MAX 45 min: a cold host sat 45 min in the cold build on 2026-12-08).
. scripts/measure/build-progress.sh
for sub in ghostty ghostty-next; do
  [ -e "$sub/.git" ] || git submodule update --init --depth 1 "$sub"
done
if [ ! -f GhosttyKit.xcframework/Info.plist ]; then
  rm -rf GhosttyKit.xcframework
  if [ -z "${GHOSTTYKIT_ARCHIVE_CACHE_DIR:-}" ] && [ -n "${CI_SHARED_CACHE_DIR:-}" ]; then
    export GHOSTTYKIT_ARCHIVE_CACHE_DIR="$CI_SHARED_CACHE_DIR/ghosttykit-archives"
  fi
  ./scripts/download-prebuilt-ghosttykit.sh
fi
res="$out/result.txt"; : > "$res"
echo "commit $(git rev-parse --short HEAD) host $(hostname -s)" >> "$res"
export CMUX_DEV_BACKEND_MODE=local CMUX_SEED_LOCAL_CACHE="$out/seeds"
mkdir -p "$CMUX_SEED_LOCAL_CACHE"
t=$SECONDS
CMUX_LIVE_CODE_SEED_DERIVED_DATA="$out/dd-seed" CMUX_LIVE_CODE_SEED_OUT="$out/seed" measure_quiet seed "$out/seed.log" bash scripts/live-code/seed.sh build HEAD live-code debug; rc=$?
echo "seed_job_s $((SECONDS - t)) rc=$rc" >> "$res"
t=$SECONDS
CMUX_LIVE_CODE_SEED=0 CMUX_LIVE_CODE_DERIVED_DATA="$out/dd-cold" measure_quiet cold "$out/cold.log" ./scripts/live-code/build.sh "$out/cold" live-code debug; rc=$?
echo "cold_first_build_s $((SECONDS - t)) rc=$rc" >> "$res"
t=$SECONDS
CMUX_LIVE_CODE_DERIVED_DATA="$out/dd-seeded" measure_quiet seeded "$out/seeded.log" ./scripts/live-code/build.sh "$out/seeded" live-code debug; rc=$?
echo "seeded_first_build_s $((SECONDS - t)) rc=$rc" >> "$res"
grep "live-code seed:" "$out/seeded.log" "$out/seed.log" | cut -c1-300 >> "$res"
cat "$res"
