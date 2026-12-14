#!/usr/bin/env bash
# cmux-next.yml cmux-scheme-compile: "Compile the cmux scheme".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -euo pipefail
# A mac-std runner can place _work on the same kernel-capped glaeda volume.
# A cold scheme build exceeds its 16 GiB quota even when the host has space.
# Keep DerivedData in the existing per-runner cache on such a host.
runner_temp_mount=""
throwaway=0
if [[ "$CMUX_NEXT_RUNNER" != glaeda-* ]]; then
  runner_temp_mount="$(df -P "${RUNNER_TEMP:-/tmp}" 2>/dev/null | awk 'NR==2 {print $NF}')" || runner_temp_mount=""
fi
if [[ "$CMUX_NEXT_RUNNER" == glaeda-* || "$runner_temp_mount" == /Volumes/glaeda-work-* ]]; then
  derived_data="$HOME/Library/Caches/cmux-next-ci/cmux-scheme/${RUNNER_NAME:-runner}"
  # Why: note-487
  if [[ -d "$derived_data" ]] && (( $(du -sg "$derived_data" | cut -f1) > 12 )); then
    echo "kept DerivedData over 12 GiB; building cold"
    rm -rf -- "$derived_data"
  fi
  # One kept DerivedData per runner grew the cache one ~13 GiB copy per glaeda runner on a host: bound it per host.
  scripts/ci/prune-cmux-scheme-derived-data.sh "$(dirname "$derived_data")" "$derived_data" || true
else
  derived_data="$RUNNER_TEMP/cmux-scheme-compile"
  throwaway=1
fi
scripts/cmux-next/check-cmux-scheme-compile.sh "$derived_data"
echo "CMUX_NEXT_DERIVED_DATA=$derived_data" >> "$GITHUB_ENV"
# Why: note-500
scripts/cmux-next/check-app-personalities.sh "$(find "$derived_data/Build/Products/Debug" -maxdepth 1 -name 'cmux DEV*.app' -print -quit)"
# The throwaway tree is never reused and later steps read only its Debug app, while a push run's DEV Release
# compile adds a second ~13 GiB tree in this job: keep only Build/Products and Logs (28 GiB in one _temp, 2026-12-14).
(( ! throwaway )) || scripts/ci/trim-scheme-derived-data.sh "$derived_data" || true
