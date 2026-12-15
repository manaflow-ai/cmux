/// The pacing every pull to refresh in the iPhone app shares (Aziz, 2026-12-04: "all swipe to refreshes
/// should have some debouncing so that there's some haptic involved. so that the user gets the feeling
/// that something was attempted").
///
/// A reload that answers at once ended the refresh in the same frame it started: the wheel never turned
/// and nothing said the pull did anything. ``run(_:)`` keeps the refresh going for at least
/// ``minimumVisible`` from the moment it starts (the pull arming it), and no longer than the work when
/// the work is slower. A pull that arrives while a refresh runs starts no second load: it waits for the
/// running one and ends with it.
///
/// Its users: the custom wheel (`ListPullToRefresh`: Workspaces, Home, paged lists), the Feed's
/// `UIRefreshControl`, and every SwiftUI `.refreshable` through `View.cmuxRefreshable(_:)`.
@MainActor
public final class RefreshPacer {
    /// How long a refresh shows at least, from the moment it starts.
    ///
    /// 0.9 s: Mail's, measured frame by frame on Aziz's recording of 2026-12-05 (iOS 27, 60 fps, two
    /// refreshes with no new mail): from the pull arming (the wheel's pop) to its slot starting to close
    /// took 0.90 and 0.93 s; the finger lifted 0.23 s after the arm both times, and the rows rested in the
    /// slot under the turning wheel for the rest. A refresh starts while the finger still holds the list
    /// (the system's `UIRefreshControl` starts it as the pull crosses its distance, and so does ours), so
    /// a minimum counted from there is the one the system's control can be given. Until 2026-12-05 it was
    /// 0.7 s, an estimate (cmux#74654): the slot then started to close as the rows reached it, which
    /// read as abrupt next to Mail (Aziz: "the duration over their refresh is graceful even without new
    /// content"). The app's own wheel (`ListPullToRefresh`) also holds 0.7 s after the lift, Mail's
    /// other measure, since it sees the finger lift.
    public nonisolated static let minimumVisible: Duration = .milliseconds(900)

    private let minimum: Duration
    private let clock: any Clock<Duration>
    /// Pulls that came while a refresh ran, each waiting for it to end.
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// A refresh is running (its work, or the rest of its minimum).
    public private(set) var isRunning = false

    /// - Parameters:
    ///   - minimum: how long a refresh shows at least (tests pass their own).
    ///   - clock: the clock it measures and waits on (tests pass one they advance by hand).
    public init(minimum: Duration = RefreshPacer.minimumVisible, clock: any Clock<Duration> = ContinuousClock()) {
        self.minimum = minimum
        self.clock = clock
        RefreshLedger.activate()
    }

    /// Runs `work` as one refresh: returns once `work` has finished and at least the minimum has passed
    /// since the call. Called while a refresh runs, it does not run `work`: it returns when the running
    /// refresh ends. A cancelled caller (a screen that went away) still lets its work finish, and skips
    /// the rest of the minimum.
    public func run(_ work: @MainActor () async -> Void) async {
        if isRunning {
            RefreshLedger.coalesced()
            await withCheckedContinuation { waiters.append($0) }
            return
        }
        isRunning = true
        RefreshLedger.began()
        let shown = await Self.paced(clock, minimum: minimum, work)
        RefreshLedger.ended(shown: shown)
        isRunning = false
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume() }
    }

    /// `work`, then the rest of `minimum` on `clock`; how long the refresh ran in all.
    private static func paced<C: Clock>(_ clock: C, minimum: Duration, _ work: @MainActor () async -> Void) async -> Duration
        where C.Duration == Duration {
        let start = clock.now
        await work()
        let rest = minimum - start.duration(to: clock.now)
        if rest > .zero { try? await clock.sleep(until: start.advanced(by: minimum), tolerance: nil) }
        return start.duration(to: clock.now)
    }
}
