#!/usr/bin/env bash
# nightly.yml, nightly-next-deltas-prebuild: stage only the expected DMG (moved out of the workflow, 480,000-byte guard).
set -euo pipefail
case "$NIGHTLY_DMG_IMMUTABLE" in */*|.*|-*) exit 1;; *.dmg) ;; *) exit 1;; esac
input="$DELTA_INPUT/$NIGHTLY_DMG_IMMUTABLE"
test -f "$input" && test ! -L "$input"
cp "$input" "$NIGHTLY_DMG_IMMUTABLE"
