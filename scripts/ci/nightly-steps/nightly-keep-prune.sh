#!/usr/bin/env bash
# Prune the nightly's kept products (one-job.sh wipe keeps each run's signed app, final DMG, nightly-out and tested
# digests in KEEP_ROOT/RUN-ATTEMPT-JOB for a grace period). Leo, 2026-12-11: "throwing away asap is not good. it needs
# grace periods/etc. i mean, if it built successfully, we often ought to just keep that."
#
# Kept, newest first:
#   - the newest CMUX_NIGHTLY_KEEP_RUNS (3), always;
#   - any other run younger than CMUX_NIGHTLY_KEEP_MAX_AGE_MIN (1440, 24 h) while the kept total stays under
#     CMUX_NIGHTLY_KEEP_MAX_GB (8).
# Everything else goes. Age alone was the bound before, and the nightly builds about hourly: one builder held 13 runs,
# 21.8 GiB, all under 24 h old, none of it declared. The byte cap is the bound now; the disk registry declares the
# directory with the same budget.
#
# Usage: nightly-keep-prune.sh KEEP_ROOT   (prints each removed run; exits 0 when KEEP_ROOT is missing)
set -euo pipefail

keep_root="${1:?usage: nightly-keep-prune.sh KEEP_ROOT}"
keep_runs="${CMUX_NIGHTLY_KEEP_RUNS:-3}"
max_age_min="${CMUX_NIGHTLY_KEEP_MAX_AGE_MIN:-1440}"
max_kb=$(( ${CMUX_NIGHTLY_KEEP_MAX_GB:-8} * 1048576 ))
[ -d "$keep_root" ] || exit 0

n=0
kept=0
total_kb=0
# ls -t: newest first by mtime (bash 3.2 has no mapfile; runs are RUN-ATTEMPT-JOB, no newlines in names)
while IFS= read -r old; do
  old="${old%/}"
  [ -d "$old" ] || continue
  n=$((n + 1))
  kb="$(du -sk "$old" 2>/dev/null | awk '{print $1}')"
  case "$kb" in ''|*[!0-9]*) kb=0 ;; esac
  if [ "$n" -le "$keep_runs" ]; then
    total_kb=$((total_kb + kb)); kept=$((kept + 1))
    continue
  fi
  if [ -z "$(find "$old" -maxdepth 0 -mmin +"$max_age_min" 2>/dev/null)" ] && [ $((total_kb + kb)) -le "$max_kb" ]; then
    total_kb=$((total_kb + kb)); kept=$((kept + 1))
    continue
  fi
  chmod -R u+w "$old" 2>/dev/null || true
  rm -rf "$old"
  echo "nightly-keep-prune: removed $old ($((kb / 1024)) MiB)"
done < <(ls -1dt "$keep_root"/*/ 2>/dev/null || true)
echo "nightly-keep-prune: kept $kept run(s), $((total_kb / 1024)) MiB, in $keep_root"
