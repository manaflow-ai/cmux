@testable import CmuxNextAgentPane
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// The New Tab pool's own warm (AgentPaneSpareWarm): a fire belongs to the arm that set it. Its deadline is a
/// DemandTimer, which claims a fire on its own queue before the warm reaches the main actor; an arm in that gap
/// replaces the claimed fire, as it replaces a deadline that has not fired (NewTabSparePressureTests' first run,
/// ultra2, 2026-12-02: two warms from one launch, the second after the memory pressure event).
///
/// The main actor is held busy until the first deadline fired, as a loaded Mac's launch holds it.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct AgentPaneSpareWarmTests {
    @MainActor private final class Runs {
        var names: [String] = []
    }

    @Test func anArmReplacesAFireThatWaitsForTheMainActor() async throws {
        let warm = AgentPaneSpareWarm(), runs = Runs()
        warm.arm(after: .milliseconds(10)) { runs.names.append("first") }
        try Self.holdMainUntilClaimed(warm)
        warm.arm(after: .milliseconds(10)) { runs.names.append("second") }
        await Self.until { runs.names.contains("second") }
        // The first fire's warm was queued on the main actor before the second deadline fired: it ran by now if ever.
        await Self.until({ runs.names.count > 1 }, within: .milliseconds(200))
        #expect(runs.names == ["second"], "a fire an arm replaced still ran: \(runs.names)")
    }

    @Test func readingIsSetOnlyWhileTheWarmReads() {
        let warm = AgentPaneSpareWarm()
        let during = warm.reading { warm.isReading }
        #expect(during && !warm.isReading, "isReading was \(during) during the read and \(warm.isReading) after it")
    }

    /// Continuous typing/scrolling cannot defer warming an empty pool past `maxDeferral`.
    @Test func continuousInputDeferralIsBoundedByMaxDeferral() async throws {
        let clock = ManualClock()
        let warm = AgentPaneSpareWarm(clock: clock, now: { clock.now.offset })
        let runs = Runs()

        warm.arm(after: .milliseconds(750), maxDeferral: .milliseconds(1500)) { runs.names.append("warm") }
        try await clock.waitForSleeper()

        // Simulate continuous input every 400 ms for 1.6 s: each reset pushes the 750 ms idle wait,
        // but must not push past the 1500 ms hard cap from the initial arm.
        for step in 1...3 {
            clock.advance(by: .milliseconds(400))
            await Task.yield()
            #expect(runs.names.isEmpty, "warm fired early at \(step * 400) ms")
            warm.arm(after: .milliseconds(750), maxDeferral: .milliseconds(1500), fromInput: true) { runs.names.append("warm") }
            try await clock.waitForSleeper()
        }
        // At t = 1200 ms, the timer is capped to fire at t = 1500 ms (300 ms remaining).
        clock.advance(by: .milliseconds(299))
        await Task.yield()
        #expect(runs.names.isEmpty, "warm fired before the 1500 ms cap")
        clock.advance(by: .milliseconds(1))
        await Self.until { runs.names == ["warm"] }
        #expect(runs.names == ["warm"], "continuous input starved the warm past maxDeferral: \(runs.names)")
    }

    /// When a test sets `delay > maxDeferral` (e.g. `idleInput = .seconds(3600)`), the cap respects `delay`.
    @Test func maxDeferralNeverShortensExplicitDelay() async throws {
        let clock = ManualClock()
        let warm = AgentPaneSpareWarm(clock: clock, now: { clock.now.offset })
        let runs = Runs()

        warm.arm(after: .seconds(3600), maxDeferral: .milliseconds(1500)) { runs.names.append("warm") }
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(10))
        await Task.yield()
        #expect(runs.names.isEmpty, "maxDeferral fired earlier than the explicit delay")
        warm.cancel()
    }

    /// Blocks the main thread until the warm's deadline fired and was claimed, so its warm waits for the main actor.
    private static func holdMainUntilClaimed(_ warm: AgentPaneSpareWarm) throws {
        let limit = ContinuousClock.now + .seconds(5)
        while warm.deadlinePending, ContinuousClock.now < limit { Thread.sleep(forTimeInterval: 0.001) }
        try #require(!warm.deadlinePending, "the deadline never fired")
    }

    private static func until(_ reached: () -> Bool, within limit: Duration = .seconds(5)) async {
        let deadline = ContinuousClock.now + limit
        while !reached(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    }
}
