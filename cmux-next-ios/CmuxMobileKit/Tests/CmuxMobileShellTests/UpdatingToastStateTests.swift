#if os(iOS)
import Foundation
@testable import CmuxMobileDesign
import Testing

/// "Updating…" is the connection banner's toast (``ConnectionBannerState/updating(id:identity:)``),
/// the one "Reconnecting…" uses (Aziz, 2026-12-05): a spinner and the words, nothing to tap, and its
/// own accessibility identifier per screen. It waits the shared quiet bound (``QuietStatusGate``,
/// 10 s), as every state with nothing to tap does.
@Suite struct UpdatingToastStateTests {
    @Test func updatingIsTheReconnectingToastsShape() {
        let updating = ConnectionBannerState.updating(id: "home.updating", identity: "mac-1")
        let reconnecting = ConnectionBannerState.reconnecting(to: "Mac", identity: "mac-1")
        #expect(updating.text == "Updating…")
        #expect(updating.showsSpinner == reconnecting.showsSpinner)
        #expect(updating.symbol == nil)
        #expect(!updating.offersRetry, "nothing to tap")
        #expect(updating.detail == nil)
        #expect(updating.elementID == "home.updating")
        #expect(updating != reconnecting, "a change of state is a new toast (and a new announcement)")
        // The same state on the next redraw is equal: the toast stays, and is announced once.
        #expect(updating == ConnectionBannerState.updating(id: "home.updating", identity: "mac-1"))
    }

    /// A dismissed Updating… stays hidden while the update lasts, as any banner does.
    @Test func aDismissalLastsWhileItUpdates() {
        let updating = ConnectionBannerState.updating(id: "workspaces.updating")
        #expect(BannerDismissal.remembered(updating, after: updating) == updating)
        #expect(BannerDismissal.remembered(updating, after: nil) == nil)
    }

    /// The gate the screens use for it waits the shared bound: a quick refresh shows nothing.
    @MainActor @Test func theGateWaitsTheSharedBound() async {
        let clock = UpdatingTestClock()
        let gate = QuietStatusGate(clock: clock)
        #expect(gate.delay == QuietStatusGate.threshold)
        #expect(QuietStatusGate.threshold == .seconds(10))
        gate.update(down: true)
        await clock.advance(by: .seconds(9))
        #expect(!gate.isShown, "under the bound: nothing")
        // A refresh that answers in time shows nothing, and the next one waits from its own start.
        gate.update(down: false)
        gate.update(down: true)
        await clock.advance(by: .seconds(9))
        #expect(!gate.isShown)
        await clock.advance(by: .seconds(1.5))
        #expect(gate.isShown, "past the bound: Updating…")
        gate.update(down: false)
        #expect(!gate.isShown, "the list answered: gone at once")
    }
}

/// A clock that moves only when the test advances it.
final class UpdatingTestClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private let lock = NSLock()
    private var instant = Instant(offset: .zero)
    private var sleepers: [(deadline: Instant, continuation: CheckedContinuation<Void, any Error>)] = []
    var now: Instant { lock.withLock { instant } }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration? = nil) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let waits = lock.withLock {
                if deadline <= instant { return false }
                sleepers.append((deadline, continuation))
                return true
            }
            if !waits { continuation.resume() }
        }
    }

    /// Lets a task that was just started reach its sleep, moves the clock, wakes what is due, and
    /// lets the woken tasks run.
    @MainActor
    func advance(by duration: Duration) async {
        for _ in 0..<20 { await Task.yield() }
        let due = lock.withLock { () -> [CheckedContinuation<Void, any Error>] in
            instant = instant.advanced(by: duration)
            let now = instant
            let due = sleepers.filter { $0.deadline <= now }.map(\.continuation)
            sleepers.removeAll { $0.deadline <= now }
            return due
        }
        for continuation in due { continuation.resume() }
        for _ in 0..<20 { await Task.yield() }
    }
}
#endif
