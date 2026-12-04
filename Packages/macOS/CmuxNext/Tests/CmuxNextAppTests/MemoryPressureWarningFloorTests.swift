import CmuxNextCompat
import CmuxNextCrashReporting
import Foundation
import Testing

/// The kernel's memory *warning* is system-wide. NEXT Nightly's Sentry issue CMUXTERM-MACOS-4ZYA (2026-12) was one Mac
/// sending a `MemoryPressure` error every few minutes while cmux's whole process tree held 1.4-1.8 GB: the Mac was full of
/// other apps, and the report named nothing in cmux to fix. A warning is now reported only when cmux's tree holds at least
/// the floor; critical, a high footprint at normal, and a previous OOM are reported as before.
@Suite struct MemoryPressureWarningFloorTests {
    nonisolated final class Sent: Sendable {
        // Lock carve-out: the reporter's sink runs on the caller's thread; the test reads after. O(1) sections.
        private let state = Mutex<[MemoryPressureReport]>([])
        var reports: [MemoryPressureReport] { state.withLock { $0 } }
        func add(_ report: MemoryPressureReport) { state.withLock { $0.append(report) } }
    }

    private static func reporter(floor: Int = MemoryPressureReporter.defaultWarningTreeFloorMegabytes) -> (MemoryPressureReporter, Sent) {
        let sent = Sent()
        let reporter = MemoryPressureReporter(limiter: MemoryPressureRateLimiter(capacity: 100), isEnabled: { true },
                                              warningTreeFloorMegabytes: floor, sink: { sent.add($0) })
        return (reporter, sent)
    }

    /// The shape of every 4ZYA report: the app at ~500 MB, a renderer at ~670 MB, the tree under 2 GB.
    private static let otherAppsFillTheMac = MemoryPressureSnapshot(
        footprintMegabytes: 499, treeFootprintMegabytes: 1_716,
        topOwners: [MemoryPressureOwner(name: "cmux Helper (Renderer)", footprintMegabytes: 666),
                    MemoryPressureOwner(name: "cmux", footprintMegabytes: 499)],
        uptimeNanos: 1)

    @Test func aWarningWhileCmuxIsSmallSendsNothing() {
        let (reporter, sent) = Self.reporter()
        #expect(reporter.note(level: .warning, snapshot: Self.otherAppsFillTheMac) == false)
        #expect(sent.reports.isEmpty, "a warning with a \(Self.otherAppsFillTheMac.treeFootprintMegabytes) MB tree was sent")
    }

    @Test func aWarningWhileCmuxHoldsTheFloorIsSent() {
        let (reporter, sent) = Self.reporter()
        let big = MemoryPressureSnapshot(footprintMegabytes: 900,
                                         treeFootprintMegabytes: MemoryPressureReporter.defaultWarningTreeFloorMegabytes,
                                         topOwners: [], uptimeNanos: 1)
        #expect(reporter.note(level: .warning, snapshot: big))
        #expect(sent.reports.map(\.kind) == [.warning])
        #expect(sent.reports.first?.treeFootprintMegabytes == MemoryPressureReporter.defaultWarningTreeFloorMegabytes)
        #expect(sent.reports.first?.event().extra?["tree_footprint_mb"] as? Int == MemoryPressureReporter.defaultWarningTreeFloorMegabytes)
    }

    @Test func criticalIsAlwaysSent() {
        let (reporter, sent) = Self.reporter()
        #expect(reporter.note(level: .critical, snapshot: Self.otherAppsFillTheMac))
        #expect(sent.reports.map(\.kind) == [.critical])
    }

    @Test func aPreviousOOMIsAlwaysSent() {
        let (reporter, sent) = Self.reporter()
        #expect(reporter.notePreviousOOM(Self.otherAppsFillTheMac))
        #expect(sent.reports.map(\.kind) == [.previousOOM])
    }

    /// The tree is never smaller than the app itself, so a snapshot without a tree (an older caller) still compares.
    @Test func aSnapshotWithoutATreeCountsTheAppOnly() {
        let snapshot = MemoryPressureSnapshot(footprintMegabytes: 3_000, topOwners: [], uptimeNanos: 1)
        #expect(snapshot.treeFootprintMegabytes == 3_000)
        let (reporter, sent) = Self.reporter()
        #expect(reporter.note(level: .warning, snapshot: snapshot))
        #expect(sent.reports.map(\.kind) == [.warning])
    }

    /// The live sample adds every process in the tree, so it is at least the app's own footprint.
    @Test func theLiveSampleCountsTheWholeTree() {
        let snapshot = MemoryPressureSnapshot.current()
        #expect(snapshot.treeFootprintMegabytes >= snapshot.footprintMegabytes)
        #expect(snapshot.treeFootprintMegabytes >= snapshot.topOwners.map(\.footprintMegabytes).max() ?? 0)
    }
}
