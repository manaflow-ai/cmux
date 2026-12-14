#!/usr/bin/env bash
# Which redraw makes a live-patched SwiftUI `body` run again on macOS, and whether its @State survives
# (docs/cmux-next/live-code.md, "SwiftUI views"). A live code patch repoints a view's `body`, but SwiftUI
# calls a body again only when something it depends on changed. The probe stands a global closure in
# for the repointed function, swaps it, tries one redraw per process and prints one JSON line each:
# which kinds of view showed the new code and which kept their @State.
#   scripts/measure/live-code-swiftui-probe.sh OUT
#   cmux-ci run --script scripts/measure/live-code-swiftui-probe.sh --ref SHA --display --class light --arg OUT
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/out-dir.sh"  # measure_out_dir: never an empty OUT
out="$(measure_out_dir live-code-swiftui-probe.sh "${1:-}")" || exit 2
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
xcrun swiftc -swift-version 5 -parse-as-library -O "$here/live-code-swiftui-probe.swift" -o "$out/probe"
: >"$out/result.jsonl"
for mode in invalidate tick env rootview id; do
  timeout 60 "$out/probe" "$mode" | tee -a "$out/result.jsonl"
done
