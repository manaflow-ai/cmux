#!/usr/bin/env bash
# First live code build, cold against seeded, on one fleet Mac (scripts/live-code/seed.sh):
#   seed   : seed.sh build HEAD, the seed job: a cold build in a recorded DerivedData, pruned and kept
#   cold   : build.sh into a fresh DerivedData with CMUX_LIVE_CODE_SEED=0
#   seeded : build.sh into a fresh DerivedData at the seed's own path; it restores the seed of HEAD first
# A seed serves only the DerivedData path it was built in (Xcode's build plan names it; seed.sh restore
# turns another path into a miss), so the seeded build uses the seed job's path, emptied after the seed was
# kept. result.txt in OUT has the seconds of each.
#   scripts/measure/live-code-seed-delta.sh OUT
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/out-dir.sh"  # measure_out_dir: never an empty OUT
out="$(measure_out_dir live-code-seed-delta.sh "${1:-}")" || exit 2
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
source scripts/measure/build-progress.sh  # measure_quiet: a quiet build still prints every 5 min (45-min silent stop)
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
measure_quiet seed "$out/seed.log" env CMUX_LIVE_CODE_SEED_DERIVED_DATA="$out/dd-seed" CMUX_LIVE_CODE_SEED_OUT="$out/seed" bash scripts/live-code/seed.sh build HEAD live-code debug; rc=$?
echo "seed_job_s $((SECONDS - t)) rc=$rc" >> "$res"
# Three 17 GB DerivedData trees do not fit a fleet Mac (cmux38 ran out of disk in the seeded build, 2026-12-08):
# the seed is kept in CMUX_SEED_LOCAL_CACHE, so its build tree goes before the cold build.
rm -rf "$out/dd-seed"
echo "disk_free_gib_after_seed $(df -g "$out" | awk 'NR==2{print $4}')" >> "$res"
t=$SECONDS
measure_quiet cold "$out/cold.log" env CMUX_LIVE_CODE_SEED=0 CMUX_LIVE_CODE_DERIVED_DATA="$out/dd-cold" ./scripts/live-code/build.sh "$out/cold" live-code debug; rc=$?
echo "cold_first_build_s $((SECONDS - t)) rc=$rc" >> "$res"
rm -rf "$out/dd-cold"
t=$SECONDS
measure_quiet seeded "$out/seeded.log" env CMUX_LIVE_CODE_DERIVED_DATA="$out/dd-seed" ./scripts/live-code/build.sh "$out/seeded" live-code debug; rc=$?
echo "seeded_first_build_s $((SECONDS - t)) rc=$rc" >> "$res"
grep "live-code seed:" "$out/seeded.log" "$out/seed.log" | cut -c1-300 >> "$res"
cat "$res"
