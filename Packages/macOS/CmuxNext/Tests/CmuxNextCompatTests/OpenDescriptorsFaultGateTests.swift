@testable import CmuxNextCompat
import Foundation
import Testing

/// The over-budget fault must not flood the unified log: Leo's NIGHTLY, held at about 1,660 descriptors
/// and 1,090 pipes, logged it several times a second until macOS quarantined the whole app's log
/// (2026-11-29 23:20:32Z), which hid the app.health reload behind an intermittent chat refresh.
@Suite struct OpenDescriptorsFaultGateTests {
    final class Clock: Sendable {
        let at = Mutex<ContinuousClock.Instant>(.now)
        func advance(_ by: Duration) { at.withLock { $0 += by } }
    }

    static let steady = OpenDescriptors(total: 1_666, pipes: 1_093)

    @Test func aSteadyCountOverBudgetLogsOncePerInterval() {
        let clock = Clock()
        let gate = OpenDescriptors.FaultGate(interval: .seconds(60), now: { clock.at.load() })
        // Five child launches a second for a minute, as on Leo's Mac: one line, not 300.
        var logged: [Int] = []
        for _ in 0..<300 {
            if let suppressed = gate.admit(Self.steady) { logged.append(suppressed) }
            clock.advance(.milliseconds(199))
        }
        #expect(logged == [0])
        // A minute after the line, the held count is logged again, naming how many it skipped.
        clock.advance(.milliseconds(400))
        #expect(gate.admit(Self.steady) == 299)
    }

    @Test func growthLogsAtOnceAndACrossingAfterRecoveryLogsAtOnce() {
        let clock = Clock()
        let gate = OpenDescriptors.FaultGate(interval: .seconds(60), now: { clock.at.load() })
        #expect(gate.admit(Self.steady) == 0)
        #expect(gate.admit(OpenDescriptors(total: 1_670, pipes: 1_100)) == nil)
        // A leak growing past the last line is the trail a leak hunt reads: logged at once.
        #expect(gate.admit(OpenDescriptors(total: 1_670, pipes: 1_093 + OpenDescriptors.FaultGate.growth)) == 1)
        // Under budget resets it: the next crossing is a new event.
        #expect(gate.admit(nil) == nil)
        #expect(gate.admit(Self.steady) == 0)
    }

    @Test func noteBudgetStillAnswersOverOrUnderWhenTheLineIsHeld() {
        let gate = OpenDescriptors.FaultGate()
        let over = OpenDescriptors(total: 10, pipes: OpenDescriptors.pipeBudget + 1)
        #expect(OpenDescriptors.noteBudget(over, gate: gate))
        #expect(OpenDescriptors.noteBudget(over, gate: gate))
        #expect(!OpenDescriptors.noteBudget(OpenDescriptors(total: 10, pipes: 3), gate: gate))
    }
}
