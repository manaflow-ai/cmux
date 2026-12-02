#!/usr/bin/env bash
# Main-thread ms of an image attachment's Copy and drag start, before and after cmux#68683 (Leo 2026-11-29: "the
# attachments when i drag and drop from finder down to cmux it causes a bunch of lag when i have multiple panes
# open"). The detector for main-thread work per attachment event (hq docs/handbook pattern page): a case whose
# after-ms grows with the picture's size is a decode or encode still on main.
#   cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/attach-main-thread.sh --ref <sha>
# By hand on a Mac: bash scripts/measure/attach-main-thread.sh [--runs N] [--sizes WxH,...]
# Output: one JSON line per picture size and case, also in artifacts/attach-main-thread/results.jsonl.
# Pane count does not enter these paths (they reach only the acting pane); scripts/measure/drag-lag.sh measures the
# Finder drag over 1 vs 6 panes.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
art="$PWD/artifacts/attach-main-thread"
mkdir -p "$art"
xcrun swiftc -O scripts/measure/attach-main-thread.swift -o "$out/attach-main-thread" 2> "$out/build.err" \
  || { echo "ATTACH-MAIN-FAIL did not compile: $(head -c 300 "$out/build.err")"; exit 1; }
"$out/attach-main-thread" "$@" | tee "$art/results.jsonl"
