#!/usr/bin/env bash
# What a DEV reload pays outside the Swift compile: a no-change reload and a one-line Swift edit,
# each with every reload log line timestamped, so the gaps say which step took the time.
#
#   scripts/measure/reload-swift-edit-profile.sh [--tag TAG] [--out DIR] [--file SWIFT_FILE] [RUN...]
#
# RUN is null (no change) or edit (appends a comment line to SWIFT_FILE, reverted after);
# default: null null edit edit. Each run is `scripts/reload.sh --tag TAG --build-only` with
# CMUX_BUILD_TIMING_SUMMARY=1 (xcodebuild's -showBuildTimingSummary), so nothing launches.
# Writes DIR/RUN-N.log (reload's log, each line after the seconds since the run started),
# DIR/RUN-N.out (its terminal output, stamped the same way) and DIR/summary.txt (wall per run).
# Run it on a warm DerivedData: the first reload of a tag is a cold build.
#
# Keep the environment the same between runs: xcodebuild hands it to SwiftPM, which keys its
# manifest cache by it, so a variable that changes per run (a pid, a counter) re-plans the build.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TAG=swiftprof
OUT=""
FILE=Packages/macOS/CmuxNext/Sources/CmuxNextActions/RustActionCatalog.swift
RUNS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag) TAG="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --file) FILE="$2"; shift 2 ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    null|edit) RUNS+=("$1"); shift ;;
    *) echo "usage: $0 [--tag TAG] [--out DIR] [--file SWIFT_FILE] [null|edit...]" >&2; exit 2 ;;
  esac
done
[[ ${#RUNS[@]} -gt 0 ]] || RUNS=(null null edit edit)
. "$ROOT/scripts/measure/out-dir.sh"
# OUT is the profile this run hands back (printed last), so it stays; with no --out, out-dir.sh makes one.
OUT="$(measure_out_dir reload-swift-edit-profile.sh "$OUT")" || exit 2
cd "$ROOT"
[[ -f "$FILE" ]] || { echo "error: no $FILE" >&2; exit 1; }
git diff --quiet -- "$FILE" || { echo "error: $FILE has local changes; the edit run would revert them" >&2; exit 1; }

now() { perl -MTime::HiRes=time -e 'printf "%.2f", time'; }
stamp() { perl -MTime::HiRes=time -ne 'BEGIN { $| = 1; $t0 = shift @ARGV } printf "%7.2f %s", time - $t0, $_' "$1"; }

n=0
for run in ${RUNS[@]+"${RUNS[@]}"}; do
  n=$((n + 1))
  name="$run-$n"
  if [[ "$run" == edit ]]; then
    printf '\n// reload-swift-edit-profile %s\n' "$(date +%s)" >> "$FILE"
  fi
  t0="$(now)"
  # reload.sh writes its body (xcodebuild included) to its own log; follow it to stamp each line.
  log="$(scripts/lib/reload-log-path.sh "$TAG" 2>/dev/null || true)"
  follow=""
  if [[ -n "$log" ]]; then
    tail -n0 -F "$log" 2>/dev/null | stamp "$t0" > "$OUT/$name.log" &
    follow=$!
  fi
  set +e
  env CMUX_BUILD_TIMING_SUMMARY=1 scripts/reload.sh --tag "$TAG" --build-only 2>&1 | stamp "$t0" > "$OUT/$name.out"
  rc="${PIPESTATUS[0]}"
  set -e
  wall="$(perl -e "printf '%.1f', $(now) - $t0")"
  if [[ -n "$follow" ]]; then sleep 1; pkill -P "$follow" 2>/dev/null || true; kill "$follow" 2>/dev/null || true; fi
  [[ "$run" == edit ]] && git checkout -- "$FILE"
  if [[ -f "$OUT/$name.log" ]]; then
    awk '/Build Timing Summary/{on=1} on && / \| /' "$OUT/$name.log" | head -8 | sed 's/^ *[0-9.]* /    /'
  fi
  echo "$name rc=$rc wall=${wall}s" | tee -a "$OUT/summary.txt"
done
echo "profile: $OUT"
