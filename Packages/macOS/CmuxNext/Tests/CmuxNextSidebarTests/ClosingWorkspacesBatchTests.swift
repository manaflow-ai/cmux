import Observation
@testable import CmuxNextSidebar
import Testing

/// Atomic batch `ClosingWorkspaces.begin(_:among:)` and `end(_:refused:reason:in:)`:
/// a bulk close mutates `@Observable var ids` once on press and once on settle, while preserving
/// the "never leave a room empty" invariant across Close Below, Close Above, and Close All.
@MainActor @Suite struct ClosingWorkspacesBatchTests {
    /// Counts synchronous `@Observable` `willSet` writes to `closing.ids`, re-arming immediately
    /// so every distinct mutation inside one synchronous call is counted.
    @MainActor private final class WriteCounter {
        var count = 0

        func watch(_ closing: ClosingWorkspaces) {
            withObservationTracking {
                _ = closing.ids
            } onChange: { [weak self, weak closing] in
                MainActor.assumeIsolated {
                    guard let self, let closing else { return }
                    self.count += 1
                    self.watch(closing)
                }
            }
        }
    }

    private func countIDWrites(on closing: ClosingWorkspaces, during body: () -> Void) -> Int {
        let counter = WriteCounter()
        counter.watch(closing)
        body()
        return counter.count
    }

    @Test func batchBeginAndEndPerformOneObservableWriteEach() {
        let room = (0..<500).map { "ws-\($0)" }
        let targets = Array(room.dropFirst()) // Close Below keeping ws-0

        // Sanity check that our observation counter sees per-item writes on the single-ID loop.
        let single = ClosingWorkspaces()
        let singleWrites = countIDWrites(on: single) {
            for id in Array(targets.prefix(5)) {
                _ = single.begin(id, among: room)
            }
        }
        #expect(singleWrites == 5)

        let closing = ClosingWorkspaces()
        var hidden: [String] = []
        let beginWrites = countIDWrites(on: closing) {
            hidden = closing.begin(targets, among: room)
        }
        #expect(beginWrites == 1, "batch begin must trigger exactly 1 @Observable write, got \(beginWrites)")
        #expect(hidden == targets)
        #expect(closing.ids == Set(targets))
        #expect(closing.survivors(room) == ["ws-0"])

        let endWrites = countIDWrites(on: closing) {
            closing.end(targets, refused: false, in: nil)
        }
        #expect(endWrites == 1, "batch end must trigger exactly 1 @Observable write, got \(endWrites)")
        #expect(closing.ids.isEmpty)
    }

    @Test func closeBelowCloseAboveAndCloseAllPreserveSurvivorInvariant() {
        let room = ["a", "b", "c", "d"]

        // Close Below: [b, c, d] all hide because "a" stays.
        let below = ClosingWorkspaces()
        #expect(below.begin(["b", "c", "d"], among: room) == ["b", "c", "d"])
        #expect(below.survivors(room) == ["a"])

        // Close Above: [a, b, c] all hide because "d" stays.
        let above = ClosingWorkspaces()
        #expect(above.begin(["a", "b", "c"], among: room) == ["a", "b", "c"])
        #expect(above.survivors(room) == ["d"])

        // Close All: last remaining member "d" is refused so the room is never empty.
        let all = ClosingWorkspaces()
        #expect(all.begin(room, among: room) == ["a", "b", "c"])
        #expect(all.ids == ["a", "b", "c"])
        #expect(all.survivors(room) == ["d"])

        // Lone workspace in a room cannot hide at all (0 @Observable writes).
        let lone = ClosingWorkspaces()
        let loneWrites = countIDWrites(on: lone) {
            #expect(lone.begin(["only"], among: ["only"]).isEmpty)
        }
        #expect(loneWrites == 0)
        #expect(lone.ids.isEmpty)
    }
}
