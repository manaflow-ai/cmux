import Foundation
import Testing

/// The iPhone host suites wait with an `until` that yields or sleeps until its condition holds, and each suite has a
/// time limit. When a condition never holds, the limit cancels the test; a wait that ignores that cancellation spins on,
/// and the test, its suite and the CI job never end. Each wait has to end with `CancellationError` once its task is
/// cancelled.
@MainActor @Suite(.timeLimit(.minutes(1))) struct MobileHostWaitCancelTests {
    @MainActor final class Ending {
        var ended = false
        var byCancellation = false
    }

    static let waits: [(name: String, wait: @MainActor () async throws -> Void)] = [
        ("IPhoneHostDaemonRetryTests.until", { try await IPhoneHostDaemonRetryTests.until { false } }),
        ("IPhoneHostIdentityRetryTests.until", { try await IPhoneHostIdentityRetryTests.until { false } }),
        ("IPhoneStartFromPhoneTests.until", { try await IPhoneStartFromPhoneTests.until { false } }),
        ("MacOfflineReasonTests.until", { try await MacOfflineReasonTests.until { false } }),
        ("PairedPhonesStayTrustedTests.until", { try await PairedPhonesStayTrustedTests.until { false } }),
    ]

    /// A wait on a condition that never holds ends soon after its task is cancelled (before, it yielded forever).
    @Test func aWaitThatNeverHoldsEndsWhenItsTestIsCancelled() async throws {
        for (name, wait) in Self.waits {
            let ending = Ending()
            let task = Task { @MainActor in
                do { try await wait() } catch is CancellationError { ending.byCancellation = true } catch {}
                ending.ended = true
            }
            task.cancel()
            let deadline = ContinuousClock.now + .seconds(5)
            while !ending.ended, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(ending.ended, "\(name) went on waiting after its task was cancelled")
            #expect(ending.byCancellation, "\(name) did not end with CancellationError")
        }
    }
}
