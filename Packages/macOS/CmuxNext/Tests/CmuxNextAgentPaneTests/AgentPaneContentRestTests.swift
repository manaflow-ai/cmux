@testable import CmuxNextAgentPane
import CmuxNextWakeupsTestSupport
import Testing

/// When what a parked New Tab page draws has rested (`AgentPaneContentRest`): the spare pool takes a parked page's
/// pictures by it. Before, the pool took a frame and three split renders per answer of the chat list, several a
/// second while chats stream, each one a show and a hide of a page nobody sees.
@MainActor @Suite struct AgentPaneContentRestTests {
    @MainActor private final class Seen {
        var generation: UInt64 = 1
        var levels: [AgentPaneContentRest.Level] = []
        let reached = ParkedSignal()
    }

    private func make(_ clock: ManualClock, _ seen: Seen) -> AgentPaneContentRest {
        let rest = AgentPaneContentRest(clock: clock) { seen.generation }
        rest.onRest = { level in
            seen.levels.append(level)
            seen.reached.fire()
        }
        return rest
    }

    /// A list that answers during every wait (chats stream) never rests, and costs one timer, not one per answer.
    @Test func contentThatKeepsChangingNeverRests() async throws {
        let clock = ManualClock(), seen = Seen()
        let rest = make(clock, seen)
        rest.note()
        for _ in 0..<6 {
            try await clock.waitForSleeper()
            for _ in 0..<5 { // five answers in one settle
                seen.generation += 1
                rest.note()
            }
            #expect(clock.sleeperCount == 1, "an answer during the wait armed another timer")
            clock.advance(by: rest.settle)
        }
        try await clock.waitForSleeper()
        #expect(seen.levels.isEmpty && rest.level == .none, "\(seen.levels)")
    }

    @Test func restedContentReachesTheShortRestThenTheLongOneAndThenKeepsNoTimer() async throws {
        let clock = ManualClock(), seen = Seen()
        let rest = make(clock, seen)
        rest.note()
        try await clock.waitForSleeper()
        clock.advance(by: rest.settle - .milliseconds(1))
        #expect(seen.levels.isEmpty)
        clock.advance(by: .milliseconds(1))
        try await seen.reached.next("the short rest")
        #expect(seen.levels == [.short] && rest.level == .short)

        try await clock.waitForSleeper()
        clock.advance(by: rest.long - rest.settle)
        try await seen.reached.next("the long rest")
        #expect(seen.levels == [.short, .long] && rest.level == .long)
        #expect(clock.sleeperCount == 0, "rested content kept a timer")
        rest.note()
        #expect(clock.sleeperCount == 0 && rest.level == .long, "a note with no change armed a timer")
    }

    @Test func aChangeAfterTheLongRestStartsOver() async throws {
        let clock = ManualClock(), seen = Seen()
        let rest = make(clock, seen)
        rest.note()
        try await clock.waitForSleeper()
        clock.advance(by: rest.settle)
        try await seen.reached.next("the short rest")
        try await clock.waitForSleeper()
        clock.advance(by: rest.long - rest.settle)
        try await seen.reached.next("the long rest")

        seen.generation += 1
        #expect(rest.level == .long, "the rest is read at a note, not on its own")
        rest.note()
        #expect(rest.level == .none)
        try await clock.waitForSleeper()
        clock.advance(by: rest.settle)
        try await seen.reached.next("the short rest of the new content")
        #expect(seen.levels == [.short, .long, .short])
    }

    @Test func resetEndsTheWait() async throws {
        let clock = ManualClock(), seen = Seen()
        let rest = make(clock, seen)
        rest.note()
        try await clock.waitForSleeper()
        rest.reset()
        #expect(rest.level == .none)
        clock.advance(by: rest.long)
        rest.note()
        try await clock.waitForSleeper()
        clock.advance(by: rest.settle)
        try await seen.reached.next("the short rest after a reset")
        #expect(seen.levels == [.short])
    }
}
