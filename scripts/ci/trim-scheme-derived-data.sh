#!/usr/bin/env bash
# Shrink a throwaway cmux scheme DerivedData to what this job still reads.
# Usage: trim-scheme-derived-data.sh DERIVED_DATA
#
# Off the kept glaeda cache, cmux-scheme-compile builds into $RUNNER_TEMP/cmux-scheme-compile (~14 GiB), and the
# job's later steps read only the app in Build/Products/Debug (the fleet parity compare, the crash gate, the
# dogfood artifact). On a feat-cmux-next push the same job then compiles the DEV Release app into a second
# RUNNER_TEMP tree (~13 GiB), so both sat on the host's disk at once: 28 GiB in one job's _temp on
# a one-job JIT runner on a CI fleet Mac (2026-12-14). The throwaway tree is never reused, so this removes everything but
# Build/Products and Logs once the compile and its checks are done. Prints what it freed.
set -euo pipefail
dd=${1:?DERIVED_DATA}
[[ -d "$dd/Build/Products" ]] || { echo "trim-scheme-derived-data: no $dd/Build/Products; left as is"; exit 0; }
before=$(du -sk "$dd" 2>/dev/null | cut -f1 || echo 0)
for entry in "$dd"/* "$dd"/.[!.]*; do
  [[ -e "$entry" || -L "$entry" ]] || continue
  case "${entry##*/}" in
    Build)
      for sub in "$entry"/* "$entry"/.[!.]*; do
        [[ -e "$sub" || -L "$sub" ]] || continue
        [[ "${sub##*/}" == Products ]] || rm -rf -- "$sub"
      done
      ;;
    Logs) ;;
    *) rm -rf -- "$entry" ;;
  esac
done
after=$(du -sk "$dd" 2>/dev/null | cut -f1 || echo 0)
echo "trim-scheme-derived-data: $dd $((before / 1024)) MiB -> $((after / 1024)) MiB (kept Build/Products and Logs)"
