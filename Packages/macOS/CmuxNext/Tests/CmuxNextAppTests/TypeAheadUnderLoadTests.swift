import CmuxNextFocus
@testable import CmuxNextApp
import Testing

/// Leo, 2026-12-12: "when i open a new tab under load sometimes my first typed characters get lost". A new tab's field
/// reports ready in one render when the machine is idle and in seconds while it is busy; keys typed meanwhile waited
/// 2 s at most and were dropped. The key router's queue, its park and its holds now wait `KeyRouter.typeAheadWait`.
@MainActor
struct TypeAheadUnderLoadTests {
    /// Over N trials of a page that reports ready 0-6 s after the first key, every key reaches the page.
    @Test func keysTypedForASlowPageAreKept() {
        let start = ContinuousClock.now
        var lost = 0
        let trials = 60
        for trial in 0..<trials {
            var queue = TypeAheadQueue(maxAge: KeyRouter.typeAheadWait)
            queue.append("hello", surface: "page", now: start)
            let ready = start + .milliseconds(trial * 100)
            if queue.take(surface: "page", now: ready) != "hello" { lost += 1 }
        }
        #expect(lost == 0, "\(lost) of \(trials) slow pages lost their keys")
    }

    /// The old 2 s bound lost the keys of every page slower than it (the before number of the same trials).
    @Test func theOldBoundLostEveryPageSlowerThanTwoSeconds() {
        let start = ContinuousClock.now
        var lost = 0
        for trial in 0..<60 {
            var queue = TypeAheadQueue()
            queue.append("hello", surface: "page", now: start)
            if queue.take(surface: "page", now: start + .milliseconds(trial * 100)) != "hello" { lost += 1 }
        }
        #expect(lost == 39) // 2.1 s to 5.9 s
    }

    /// The bound still ends: text older than it is never typed late, and a drop keeps the queue's bound.
    @Test func theBoundStillEnds() {
        let start = ContinuousClock.now
        var queue = TypeAheadQueue(maxAge: KeyRouter.typeAheadWait)
        queue.append("x", surface: "page", now: start)
        #expect(queue.take(surface: "page", now: start + KeyRouter.typeAheadWait + .milliseconds(1)) == nil)
        queue.drop()
        queue.append("y", surface: "page", now: start)
        #expect(queue.take(surface: "page", now: start + .seconds(5)) == "y")
    }

    /// The router's wait outlasts a busy machine's page start.
    @Test func theHoldsAndTheParkWaitAsLong() {
        #expect(KeyRouter.typeAheadWait >= .seconds(8))
    }
}
