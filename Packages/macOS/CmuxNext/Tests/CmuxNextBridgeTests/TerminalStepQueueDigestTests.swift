import CmuxNextBridge
import CmuxNextDaemon
import Foundation
import Testing

/// T7 (digest self-repair): an idle screen digest still queued for the view when a READY arrives describes the
/// screen that READY replaces, so the READY drops it with the queued output; comparing it after the restore would
/// see a false drift.
struct TerminalStepQueueDigestTests {
    private let digest = TerminalScreenDigest(generation: 2, offset: 40, version: 1, alternate: false, cols: 80,
                                              rows: 1, cursorX: 0, cursorY: 0, rowHashes: [7])

    private func drain(_ queue: TerminalStepQueue) async -> [TerminalStreamPlan.Step] {
        queue.finish()
        var steps: [TerminalStreamPlan.Step] = []
        while let step = await queue.next() { steps.append(step) }
        return steps
    }

    @Test func aReadyDropsAQueuedDigest() async {
        let queue = TerminalStepQueue()
        let ready = TerminalSnapshotFrame(phase: .ready, generation: 3, offset: 0, version: 1, cols: 80, rows: 1,
                                          data: Data([1]))
        await queue.push(.output(Data("a".utf8)))
        await queue.push(.digest(digest))
        await queue.push(.snapshot(ready))
        #expect(await drain(queue) == [.snapshot(ready)])
    }

    @Test func aDigestAfterTheReadyStays() async {
        let queue = TerminalStepQueue()
        let ready = TerminalSnapshotFrame(phase: .ready, generation: 3, offset: 0, version: 1, cols: 80, rows: 1,
                                          data: Data([1]))
        await queue.push(.snapshot(ready))
        await queue.push(.digest(digest))
        #expect(await drain(queue) == [.snapshot(ready), .digest(digest)])
    }
}
