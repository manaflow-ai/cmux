#!/usr/bin/env bash
# measure: one settled SidebarDocSections.sections pass at 100, 1,000 and 10,789 rows, after (this checkout) and
# before (SidebarDocBridging.swift as scripts/measure/fixtures/SidebarDocBridging.before-75753.swift.txt), on one Mac in
# one job, through SidebarDocSettledPassBenchTests (release build). Prints SIDEBAR-DOC-SETTLED-BENCH lines tagged arm=.
# Run: cmux-ci test --paths Packages/macOS -- bash scripts/measure/sidebar-doc-settled-ab.sh
set -euo pipefail
root=$(git rev-parse --show-toplevel)
file=Packages/macOS/CmuxNext/Sources/CmuxNextBridge/SidebarDocBridging.swift
before=$root/scripts/measure/fixtures/SidebarDocBridging.before-75753.swift.txt
cd "$root/Packages/macOS/CmuxNext"
run() { swift test -c release --filter SidebarDocSettledPassBenchTests 2>&1 | tee /tmp/bench-$1.log | grep -E "SIDEBAR-DOC-SETTLED-BENCH" | sed "s/^/arm=$1 /"; }
run after
cp "$root/$file" /tmp/after.swift
cp "$before" "$root/$file"
trap "cp /tmp/after.swift $root/$file" EXIT
run before
grep -E "error:|failed" /tmp/bench-*.log | head -20 || true
