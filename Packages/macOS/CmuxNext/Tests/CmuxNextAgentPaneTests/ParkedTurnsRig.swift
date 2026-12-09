import CmuxNextWakeups
import CmuxNextWakeupsTestSupport
import Testing

/// A scheduler whose frames the test fires and a clock the test moves, for the spare pool's turns at rest
/// (`AgentPaneParkedWork`, `AgentPaneContentRest`, `AgentPaneParkedSpares`).
///
/// No test polls or reads the wall clock: a test moves the clock to a deadline, awaits the moment the code under
/// test asks the scheduler for frames (its link starts), then fires frames until it asks for no more. A limit on the
/// wall clock only ends a test that fails.
@MainActor final class ParkedTurnsRig {
    let clock = ManualClock()
    let work: MainWorkScheduler
    private let asks: Asks
    private let uptime: Uptime
    private var time = 10.0

    init() {
        let asks = Asks(), uptime = Uptime()
        (self.asks, self.uptime) = (asks, uptime)
        work = MainWorkScheduler.testing(budget: MainFrameBudget(uptimeNanos: uptime.read)) { _ in FakeLink(asks) }
    }

    /// Whether the code under test asks for frames now (a turn is queued).
    var asking: Bool { !asks.stopped }

    /// One display frame, on time (background work runs only in such a frame).
    func frame() {
        uptime.now += 16_700_000
        time += 0.0167
        work.frameDidFire(timestamp: time, refreshInterval: 1.0 / 60)
    }

    /// `count` frames, with a main-actor turn after each: a deadline that is due runs.
    func frames(_ count: Int) async {
        for _ in 0..<count {
            frame()
            await Task.yield()
        }
    }

    /// The next ask for frames that no call took yet: a turn was queued.
    func asked() async throws { try await asks.next() }

    /// Fires frames until the queue asks for no more. Background work can wait some frames for one with idle time,
    /// so the count of frames has a bound and no clock is read.
    func drain() throws {
        var fired = 0
        while !asks.stopped, fired < 120 {
            frame()
            fired += 1
        }
        try #require(asks.stopped, "the queue still asked for frames after \(fired) of them")
    }

    /// A turn is queued (or is, once a deadline that is due ran): waits for it, then runs it and those it queues.
    func runQueued() async throws {
        try await asked()
        try drain()
    }

    /// A timer is asleep on the clock, then the clock moves by `duration`.
    func advance(by duration: Duration) async throws {
        try await clock.waitForSleeper()
        clock.advance(by: duration)
    }

    /// `CLOCK_UPTIME_RAW` nanoseconds the test moves (the frame budget's clock).
    @MainActor private final class Uptime {
        var now: UInt64 = 1_000_000_000
        var read: () -> UInt64 { { [self] in self.now } }
    }

    /// When the queue asks the scheduler for frames (the link is made, or resumed) and when it stops (the link pauses).
    @MainActor private final class Asks {
        nonisolated struct NoFrames: Error, CustomStringConvertible {
            var description: String { "no turn was queued for a frame" }
        }

        /// The queue asks for no frames now.
        private(set) var stopped = true
        private var count = 0
        private var taken = 0
        private var waiter: CheckedContinuation<Void, Never>?

        func began() {
            stopped = false
            count += 1
            wake()
        }

        func ended() { stopped = true }

        private func wake() {
            waiter?.resume()
            waiter = nil
        }

        /// The next ask for frames that no call took yet. Only a test that fails waits `limit` on the wall clock.
        func next(within limit: Duration = .milliseconds(2_500)) async throws {
            if count == taken {
                let late = DemandTimer(owner: "ParkedTurnsRig.asks", ledger: WakeupLedger())
                await withCheckedContinuation { (asked: CheckedContinuation<Void, Never>) in
                    waiter = asked
                    late.schedule(after: limit) { @MainActor [weak self] in self?.wake() }
                }
                late.cancel()
            }
            guard count > taken else { throw NoFrames() }
            taken = count
        }
    }

    @MainActor private final class FakeLink: FrameLink {
        private let asks: Asks
        var isPaused = false {
            didSet {
                guard isPaused != oldValue else { return }
                if isPaused { asks.ended() } else { asks.began() }
            }
        }

        init(_ asks: Asks) {
            self.asks = asks
            asks.began()
        }

        func invalidate() { asks.ended() }
    }
}

/// Something a test waits for without polling (a picture taken, a level reached): the code under test fires it, the
/// test awaits the next one. Only a test that fails waits `limit` on the wall clock.
@MainActor final class ParkedSignal {
    nonisolated struct Missing: Error, CustomStringConvertible {
        let what: String
        var description: String { "never happened: \(what)" }
    }

    private(set) var count = 0
    private var taken = 0
    private var waiter: CheckedContinuation<Void, Never>?

    func fire() {
        count += 1
        wake()
    }

    private func wake() {
        waiter?.resume()
        waiter = nil
    }

    /// The next firing that no call took yet.
    func next(_ what: String, within limit: Duration = .milliseconds(2_500)) async throws {
        if count == taken {
            let late = DemandTimer(owner: "ParkedSignal", ledger: WakeupLedger())
            await withCheckedContinuation { (fired: CheckedContinuation<Void, Never>) in
                waiter = fired
                late.schedule(after: limit) { @MainActor [weak self] in self?.wake() }
            }
            late.cancel()
        }
        guard count > taken else { throw Missing(what: what) }
        taken += 1
    }
}
