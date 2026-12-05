import CoreGraphics
import Foundation
import Testing
import CmuxNextWakeups
@testable import CmuxNextMobileHost

/// CMUX-2252: the person is away from this Mac when the screen is locked, the displays or the Mac sleep, or no input
/// came for two minutes; any one is enough, and all must end for them to be back.
@MainActor @Suite(.serialized) struct AskPresenceTests {
    @Test func anyOneSignalMakesThePersonAway() {
        #expect(!AskPresence.State().away)
        #expect(AskPresence.State(locked: true).away)
        #expect(AskPresence.State(displaysAsleep: true).away)
        #expect(AskPresence.State(macAsleep: true).away)
        #expect(AskPresence.State(idle: true).away)
    }

    @Test func awayFollowsEachChangeUntilEverySignalEnds() {
        let presence = AskPresence(events: FakeInput(idleSeconds: 0))
        presence.change { $0.locked = true }
        presence.change { $0.displaysAsleep = true }
        #expect(presence.away)
        presence.change { $0.locked = false }
        #expect(presence.away, "the displays still sleep")
        presence.change { $0.displaysAsleep = false }
        #expect(!presence.away)
    }

    /// Two minutes since the last input when presence starts: away at once, with no timer left running.
    @Test func noInputForTwoMinutesIsAway() {
        let idle = AskPresence(events: FakeInput(idleSeconds: 121))
        idle.start()
        defer { idle.stop() }
        #expect(idle.away)
        let busy = AskPresence(events: FakeInput(idleSeconds: 3))
        busy.start()
        defer { busy.stop() }
        #expect(!busy.away)
    }
}

@MainActor private final class FakeInput: SessionInputEvents {
    let idleSeconds: TimeInterval
    init(idleSeconds: TimeInterval) { self.idleSeconds = idleSeconds }
    func secondsSinceLastInput() -> TimeInterval { idleSeconds }
    func secondsSinceLastEvent(_ type: CGEventType) -> TimeInterval { idleSeconds }
    var isAppActive: Bool { false }
    func observeDispatch(_ dispatched: @escaping @MainActor @Sendable (_ timestamp: TimeInterval, _ isKeyOrClick: Bool) -> Void) -> Bool { true }
}
