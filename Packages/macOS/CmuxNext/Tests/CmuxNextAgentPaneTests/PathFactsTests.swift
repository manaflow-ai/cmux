#if canImport(Darwin)
@testable import CmuxNextAgentPane
@testable import CmuxNextCompat
import Foundation
import Testing

/// The path facts main-actor code reads instead of the disk (#79699: `AcpmuxPathPolicy.canonical`
/// 1144 ms and `WorkingURL.isDirectory` 668 ms on the main thread of cmux NEXT Nightly).
@Suite(.serialized) struct PathFactsTests {
    /// A clock and a read counter a test drives.
    nonisolated final class Rig: Sendable {
        let state = Mutex((time: 0.0, reads: [String]()))
        var time: TimeInterval {
            get { state.withLock { $0.time } }
            set { state.withLock { $0.time = newValue } }
        }
        var reads: [String] { state.withLock { $0.reads } }

        func facts(lifetime: TimeInterval = 30, capacity: Int = 512) -> PathFacts<String?> {
            PathFacts(lifetime: lifetime, capacity: capacity, now: { [self] in time }) { [self] path in
                state.withLock { $0.reads.append(path) }
                return path == "/gone" ? nil : path.uppercased()
            }
        }
    }

    /// Waits until the off-main reads the rig counted reach `count` (a lookup's refresh is detached).
    static func until(_ rig: Rig, reads count: Int) async throws {
        for _ in 0..<400 where rig.reads.count < count { try await Task.sleep(for: .milliseconds(5)) }
        #expect(rig.reads.count == count)
    }

    @Test func aResolvedPathIsKnownWithoutAnotherRead() async {
        let rig = Rig()
        let facts = rig.facts()
        #expect(await facts.resolve("/a") == "/A")
        for _ in 0..<5 {
            guard case .known(let value) = facts.lookup("/a") else { Issue.record("not known"); return }
            #expect(value == "/A")
        }
        #expect(facts.value("/a") == "/A")
        #expect(rig.reads == ["/a"], "a known path read the disk again")
    }

    @Test func aMissingPathIsRememberedAsMissing() async {
        let rig = Rig()
        let facts = rig.facts()
        #expect(await facts.resolve("/gone") == nil)
        guard case .known(let value) = facts.lookup("/gone") else { Issue.record("not known"); return }
        #expect(value == nil)
        #expect(rig.reads == ["/gone"])
    }

    /// The main thread never reads a path it looks up: an unknown path is read off it, once.
    @Test func anUnknownLookupReadsOffTheMainThreadOnce() async throws {
        let rig = Rig()
        let facts = rig.facts()
        let first = await MainActor.run { () -> Bool in
            if case .unknown = facts.lookup("/b") { true } else { false }
        }
        #expect(first)
        _ = await MainActor.run { facts.lookup("/b") } // still reading: no second read
        try await Self.until(rig, reads: 1)
        #expect(await MainActor.run { facts.known("/b") } == .some("/B"))
        #expect(rig.reads == ["/b"])
    }

    /// An old answer is still given at once, and a read off the main thread refreshes it.
    @Test func anOldAnswerIsGivenAndRefreshed() async throws {
        let rig = Rig()
        let facts = rig.facts(lifetime: 10)
        _ = await facts.resolve("/c")
        rig.time = 11
        guard case .known(let stale) = facts.lookup("/c") else { Issue.record("not known"); return }
        #expect(stale == "/C")
        try await Self.until(rig, reads: 2)
    }

    @Test func pastCapacityTheOldestGo() async {
        let rig = Rig()
        let facts = rig.facts(capacity: 4)
        for (index, path) in ["/1", "/2", "/3", "/4"].enumerated() {
            rig.time = Double(index)
            _ = await facts.resolve(path)
        }
        rig.time = 5
        _ = await facts.resolve("/5")
        #expect(facts.known("/5") != nil)
        #expect(facts.known("/4") != nil)
        if case .known = facts.lookup("/1") { Issue.record("the oldest path stayed past capacity") }
    }

    /// The real reads go through the detector's seam: a main-thread call is recorded (Debug, bench,
    /// Nightly), off the main thread nothing is (#79699's guard against a new main-thread caller).
    @Test func theDiskReadsAreCheckedSeams() async throws {
        #if DEBUG || CMUX_BLOCKING_CHECKS
        let folder = FileManager.default.temporaryDirectory.path
        let table = BlockingViolationTable(mode: .record)
        await BlockingViolationTable.$scoped.withValue(table) {
            await Task.detached {
                _ = AcpmuxPathPolicy.canonical(folder)
                _ = AcpmuxPathPolicy.isDirectory(folder)
                _ = WorkingURL.isDirectory(folder)
            }.value
            #expect(BlockingDetector(table: table).sites.isEmpty, "off the main thread is no violation")
            await MainActor.run {
                _ = AcpmuxPathPolicy.canonical(folder)
                _ = AcpmuxPathPolicy.isDirectory(folder)
                _ = WorkingURL.isDirectory(folder)
            }
        }
        let sites = BlockingDetector(table: table).sites
        #expect(sites.count == 3, "each main-thread read is a recorded site: \(sites)")
        #expect(sites.allSatisfy { $0.kind == .fileIO })
        #endif
    }

    /// A pane's remembered reads agree with the disk read: a canonical folder and a real folder.
    @Test func aPanesFactsMatchTheDisk() async {
        let sessions = AcpmuxPaneSessions()
        let folder = FileManager.default.temporaryDirectory.path
        let canonical = await sessions.paths.resolve(folder)
        #expect(canonical == AcpmuxPathPolicy.canonical(folder))
        #expect(sessions.paths.known(folder) == .some(canonical))
        #expect(await sessions.directories.resolve(folder))
        #expect(sessions.directories.known(folder) == true)
        #expect(await WorkingURL.isDirectoryOffMain(folder))
        #expect(!(await WorkingURL.isDirectoryOffMain("relative/path")))
    }
}
#endif
