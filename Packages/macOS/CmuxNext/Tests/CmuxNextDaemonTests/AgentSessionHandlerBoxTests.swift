import CmuxNextCompat
@testable import CmuxNextDaemon
import Foundation
import Testing

/// Regression test for the `AgentSessionAttachClient` `HandlerBox` stack-overflow crash:
/// reading `current` on every daemon push event must not wrap the stored closure in
/// reabstraction thunks (which previously grew 2 frames per event until releasing the
/// handler overflowed the reader thread's 544 KB stack).
@Suite nonisolated struct AgentSessionHandlerBoxTests {
    @Test func readingCurrentManyTimesDoesNotDeepenCallStack() throws {
        let depths = Depths()
        let box = HandlerBox()
        box.set { _, _ in depths.note() }

        let first = try #require(box.current)
        first("agent-session-record", Data())

        for _ in 0..<2_000 {
            _ = box.current
        }

        let after = try #require(box.current)
        after("agent-session-record", Data())

        // Clearing and releasing after thousands of reads must also stay shallow.
        let taken = box.take()
        #expect(taken != nil)
        #expect(box.current == nil)
        #expect(box.take() == nil)

        let seen = depths.values.load()
        #expect(seen.count == 2)
        #expect(seen.last == seen.first, "stack depth grew from \(seen.first ?? 0) to \(seen.last ?? 0) frames")
    }
}

private nonisolated final class Depths: Sendable {
    let values = Mutex<[Int]>([])

    @inline(never)
    nonisolated func note() {
        let depth = Thread.callStackReturnAddresses.count
        values.withLock { $0.append(depth) }
    }
}
