@testable import CmuxNextAgentPane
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
