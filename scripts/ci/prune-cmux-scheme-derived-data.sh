#!/usr/bin/env bash
# Bound the cmux scheme's kept DerivedData per host, not per runner.
# Usage: prune-cmux-scheme-derived-data.sh ROOT OWN_DIR
#
# cmux-scheme-compile keeps one DerivedData per glaeda runner under ROOT (ROOT/<RUNNER_NAME>, up to ~13 GiB each).
# A host runs up to 19 glaeda runners, so the cache grew one copy per runner that took the job: a CI Mac went from
# 40 GiB to 0.1 GiB free in under an hour (2026-12-14) and only the disk pressure pass gave it back.
# This keeps OWN_DIR, every sibling a build is writing now (a file in it written within ACTIVE_MIN minutes), and the
# KEEP_IDLE most recently used idle siblings; every other sibling is removed. Prints one line per removal.
set -euo pipefail
root=${1:?ROOT}
own=${2:?OWN_DIR}
keep_idle=${CMUX_SCHEME_DD_KEEP_IDLE:-1}
active_min=${CMUX_SCHEME_DD_ACTIVE_MIN:-30}
[[ -d "$root" ]] || exit 0
kept=0
# newest first by the folder's own mtime
while IFS= read -r dir; do
  dir=${dir%/}
  [[ "$dir" == "${own%/}" ]] && continue
  if [[ -n "$(find "$dir" -maxdepth 2 -mmin "-$active_min" -print -quit 2>/dev/null)" ]]; then
    continue  # another runner's build is writing it
  fi
  if (( kept < keep_idle )); then
    kept=$((kept + 1))
    continue
  fi
  echo "removed idle cmux-scheme DerivedData $dir (keeps $keep_idle idle per host)"
  rm -rf -- "$dir"
done < <(ls -1dt "$root"/*/ 2>/dev/null || true)
