#!/usr/bin/env bash
# Compile the actual probe with a synthetic tree. No app, GUI or minute-long delay.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out="$(mktemp -d "${TMPDIR:-/tmp}/launch-matrix-counters.XXXXXX")"
cp "$here/../launch-matrix.swift" "$out/main.swift"
cat > "$out/counters.swift" <<'SWIFT'
func testLaunchCounters() {
    var before = Usage(at: 100)
    before.add(1, ProcUse(start: 10, cpuMs: 500, read: 1, written: 3, wakeups: 5,
                          name: "app", threads: ["main": 250]))
    before.add(2, ProcUse(start: 20, cpuMs: 90_000, read: 90, written: 90, wakeups: 90))
    before.add(3, ProcUse(start: 30, cpuMs: 60_000, read: 60, written: 60, wakeups: 60,
                          threads: ["worker": 50_000]))
    var after = Usage(at: 200)
    after.add(1, ProcUse(start: 10, cpuMs: 32_500, read: 3, written: 5, wakeups: 7,
                         name: "app", threads: ["main": 30_250]))
    // PID 2 exited. PID 3 now belongs to another process, even with the same thread name.
    after.add(3, ProcUse(start: 120, cpuMs: 18_000, read: 1, written: 4, wakeups: 3,
                         name: "replacement", threads: ["worker": 15_000]))
    after.add(4, ProcUse(start: 150, cpuMs: 4_000, read: 3, written: 1, wakeups: 1))
    // An existing service joined this tree. Its pre-interval work is unknown.
    after.add(5, ProcUse(start: 40, cpuMs: 80_000, read: 80, written: 80, wakeups: 80))
    precondition(after.cpuMs < before.cpuMs)
    let delta = after.since(before)
    precondition(delta.cpuMs == 54_000 && delta.read == 6 && delta.written == 7 && delta.wakeups == 6)
    precondition(delta.processes.count == 3 && delta.processes[1]?.threads["main"] == 30_000)
    precondition(delta.processes[3]?.threads["worker"] == 15_000)
    let top = spenders(delta, 60_000)
    precondition(top.count == 1 && top[0]["name"] as? String == "app")
    precondition(top[0]["cpu_pct"] as? Double == 53.3 && top[0]["written_mb"] as? Double == 2)
    precondition(after.since(after).cpuMs == 0 && before.since(Usage(at: 0)).cpuMs == before.cpuMs)
    print("launch-matrix counters: 90% of a core, 53.3% in the top process")
}
SWIFT
# This probe imports AppKit and Darwin, so it is a macOS-only compile. The
# tooling test also runs on Linux to cover the rest of the measure scripts.
# Keep the platform boundary explicit rather than failing with "xcrun not found".
if [[ "$(uname -s)" != Darwin ]]; then
    echo "SKIP launch-matrix counters: macOS AppKit probe on $(uname -s)"
    exit 0
fi
xcrun swiftc -D TEST_LAUNCH_COUNTERS "$out/main.swift" "$out/counters.swift" -o "$out/test"
LM_GROWTH_TOP=1 "$out/test" counters
