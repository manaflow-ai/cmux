#!/usr/bin/env bash
# Model-check LayoutRows.tla (plans/cmux-next/rows.md) with TLC.
#   main:    LayoutRows.cfg (one client, three ops), LayoutRows_2clients.cfg (two clients,
#            two ops) and LayoutRows_dock3.cfg (three columns, outer two dock);
#            every invariant and R6_OwnPlaceComplete; must pass.
#   mutants: LayoutRows_<bug>.cfg, one deliberate defect each; each must violate its expected property.
# Usage: run-rows-tlc.sh [main|mutants|all] (default all). Needs Java 11+.
# TLC_WORKERS overrides 2; the main run needs about 4 GB of heap.
set -euo pipefail

TLA_VERSION=1.7.4
TLA_SHA256=936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88
CACHE_DIR="${CMUX_TLA_CACHE:-$HOME/.cache/cmux-tla}"
JAR="$CACHE_DIR/tla2tools-$TLA_VERSION.jar"
WORKERS="${TLC_WORKERS:-2}"
HERE="$(cd "$(dirname "$0")" && pwd)"

mode="${1:-all}"
if [[ $# -gt 1 || ( "$mode" != main && "$mode" != mutants && "$mode" != all ) ]]; then
  echo "usage: $0 [main|mutants|all]" >&2; exit 2
fi

if ! java -version >/dev/null 2>&1; then
  echo "error: java not found; install a JDK (11+) or put one on PATH. TLC was not run." >&2
  exit 2
fi
mkdir -p "$CACHE_DIR"
if [ ! -f "$JAR" ] || ! echo "$TLA_SHA256  $JAR" | shasum -a 256 -c - >/dev/null 2>&1; then
  tmp="$JAR.tmp.$$"
  curl -fsSL -o "$tmp" "https://github.com/tlaplus/tlaplus/releases/download/v$TLA_VERSION/tla2tools.jar"
  if ! echo "$TLA_SHA256  $tmp" | shasum -a 256 -c - >/dev/null; then
    rm -f "$tmp"; echo "error: tla2tools.jar sha256 mismatch" >&2; exit 3
  fi
  mv "$tmp" "$JAR"
fi

run() ( # $1 = config, $2 = expected TLC exit, $3 = named property diagnostic
  local meta rc=0
  meta="$(mktemp -d "${TMPDIR:-/tmp}/tlc-rows.XXXXXX")" || return 1
  trap 'rm -rf "$meta"' EXIT
  echo "== TLC $1 =="
  if [[ $# -eq 1 ]]; then
    (cd "$HERE" && java -XX:+UseParallelGC -Xmx4g -cp "$JAR" tlc2.TLC \
        -workers "$WORKERS" -deadlock -metadir "$meta" -config "$1" LayoutRows.tla) || rc=$?
    return "$rc"
  fi
  (cd "$HERE" && java -XX:+UseParallelGC -Xmx4g -cp "$JAR" tlc2.TLC \
      -workers "$WORKERS" -deadlock -metadir "$meta" -config "$1" LayoutRows.tla) >"$meta/out.txt" 2>&1 || rc=$?
  if cat "$meta/out.txt" && [[ "$rc" -eq "$2" ]] && grep -Fxq "Error: $3 is violated." "$meta/out.txt"; then
    echo "OK: $1 violated $3 (TLC exit $rc)"
    return 0
  fi
  echo "FAIL: $1 expected $3 violation (TLC exit $2), got exit $rc without matching evidence" >&2
  return 1
)

status=0
if [ "$mode" = main ] || [ "$mode" = all ]; then
  run LayoutRows.cfg || { echo "FAIL: LayoutRows.cfg did not pass"; status=1; }
  run LayoutRows_2clients.cfg || { echo "FAIL: LayoutRows_2clients.cfg did not pass"; status=1; }
  run LayoutRows_dock3.cfg || { echo "FAIL: LayoutRows_dock3.cfg did not pass"; status=1; }
  run LayoutRows_frame.cfg || { echo "FAIL: LayoutRows_frame.cfg did not pass"; status=1; }
fi
if [ "$mode" = mutants ] || [ "$mode" = all ]; then
  # These names and the expected detector are the historical LayoutRows
  # counterexamples in formal/README.md. TLC 1.7.4 uses 12 for invariant
  # violations and 13 for action violations; all other outcomes are failures.
  run LayoutRows_keepEmptyRow.cfg 12 "Invariant R2_NoEmptyContainer" || status=1
  run LayoutRows_dock3_noDockNormalize.cfg 12 "Invariant R5_DockConsistent" || status=1
  run LayoutRows_ownPlaceRowOnly.cfg 13 "Action property R6_OwnPlaceComplete" || status=1
  run LayoutRows_noDedup.cfg 12 "Invariant ExactlyOnce" || status=1
  run LayoutRows_noFocusRepair.cfg 12 "Invariant ViewValid" || status=1
  run LayoutRows_focusColumnFirst.cfg 12 "Invariant FocusStaysLocal" || status=1
  run LayoutRows_respawnDropsTab.cfg 12 "Invariant R3_TabConservation" || status=1
  run LayoutRows_frame_dockAllowsRows.cfg 12 "Invariant E3_BandOneRow" || status=1
  run LayoutRows_frame_pinRowNoCascade.cfg 12 "Invariant R2_NoEmptyContainer" || status=1
  run LayoutRows_frame_orientTouchesPins.cfg 13 "Action property E7_OrientationOnly" || status=1
fi
exit $status
