import Foundation
import Observation

/// The one "now" every relative time reads (Workspaces rows, filter and
/// alerts, Settings → Devices): it ticks on each minute mark, so every
/// surface formats the same Mac against the same instant and redraws
/// together. Observable: a view that reads `now` refreshes on the tick.
@MainActor
@Observable
public final class MinuteClock {
    public static let shared = MinuteClock()

    /// The time of the latest tick (launch, then each minute mark). Not
    /// rounded: a Mac seen 3 days before launch reads "3d", not "2d".
    public private(set) var now: Date
    /// `now` for a surface clock, which is told of each tick and must not be a reader of `now`:
    /// what reads `now` while a view's body runs is redrawn by the next tick, and a surface
    /// clock is first made inside the body of the list that reads it.
    @ObservationIgnored fileprivate private(set) var latest: Date
    @ObservationIgnored private var ticker: Task<Void, Never>?
    /// False for a held clock (tests): `setActive` never starts it.
    @ObservationIgnored private let ticks: Bool
    /// The surface clocks that follow this one (``SurfaceMinuteClock``), told of each new time.
    @ObservationIgnored private var surfaces: [() -> SurfaceMinuteClock?] = []

    /// `ticking: false` holds `now` (tests).
    public init(now: Date = Date(), ticking: Bool = true) {
        self.now = now
        latest = now
        ticks = ticking
        if ticking { start() }
    }

    /// The clock is waiting for its next minute mark.
    public var isTicking: Bool { ticker != nil }

    /// Follows the app's state: the background pauses the ticks (no wake each
    /// minute for times nobody sees); the foreground reads the time at once, so
    /// every relative time is current on return, then ticks on the minute marks.
    public func setActive(_ active: Bool) {
        guard ticks else { return }
        if !active {
            ticker?.cancel()
            ticker = nil
        } else if ticker == nil {
            tick(at: Date())
            start()
        }
    }

    /// A tick: the new time, for every reader of `now` and every surface clock that follows.
    /// The ticker's own step; a held clock's tests call it with a time.
    func tick(at date: Date) {
        latest = date
        now = date
        surfaces.removeAll { $0() == nil }
        for surface in surfaces { surface()?.clockTicked() }
    }

    fileprivate func follow(_ surface: SurfaceMinuteClock) {
        surfaces.append { [weak surface] in surface }
    }

    /// The minute mark at or before `date`.
    public nonisolated static func mark(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded(.down) * 60)
    }

    private func start() {
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                // An intentional, bounded wait: until the next minute mark.
                let next = Self.mark(Date()).addingTimeInterval(60)
                try? await Task.sleep(for: .seconds(max(0.05, next.timeIntervalSinceNow)))
                guard let self, !Task.isCancelled else { return }
                if Self.ticksAtRest { self.tickAtRest() } else { self.tick(at: Date()) }
            }
        }
    }

    /// `devswitch.clock.tick` at `idle`: the tick waits for the main run loop's default mode. A
    /// tick redraws every relative time that reads `now` in one SwiftUI transaction; at the minute
    /// mark that lands inside a scroll (a finger down or the glide after it, which run the loop in
    /// its tracking mode) as often as outside one.
    static let ticksAtRest = RestFix.on(.clockTick, "idle", forced: "clock")

    #if DEBUG
    /// A tick now, as the minute mark's (the rest bench measures what one costs).
    public func tickForBench() {
        if Self.ticksAtRest { tickAtRest() } else { tick(at: Date()) }
    }
    #endif

    private func tickAtRest() {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.ticker != nil else { return }
                self.tick(at: Date())
            }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}

/// The minute clock as one surface reads it (a tab's list): the clock's time while the surface
/// is showing, the last time it read while it is not, and the clock's time at once when it
/// shows again. A tick redraws every view that read `now`, and a list in a tab that is not
/// selected, or under a pushed page, is still alive: reading the shared clock, the Workspaces
/// list rebuilt its rows on every minute mark inside a frame of whatever was on screen
/// (17 to 19 ms of main thread under a Chief conversation on the iOS 27.2 simulator,
/// 2026-12-12: one late frame a minute).
@MainActor
@Observable
public final class SurfaceMinuteClock {
    /// The Workspaces list's clock.
    public static let workspaces = SurfaceMinuteClock()

    /// The time the surface shows: the clock's at its latest tick while the surface was showing.
    public private(set) var now: Date
    @ObservationIgnored private let clock: MinuteClock
    /// The views that show the surface now. By name, not a count: a view that appears twice,
    /// or leaves after the one that replaced it has appeared, still holds once.
    @ObservationIgnored private var showing: Set<String> = []

    public init(following clock: MinuteClock = .shared) {
        self.clock = clock
        // `latest`, not `now`: the Workspaces list makes its clock the first time its body reads
        // it, and reading `now` there made that body a reader of the shared clock. The first
        // minute mark after launch then ran the list's body again, shown or not (2026-12-12: once
        // per launch, 21.5 ms inside a frame of a Chief conversation).
        now = clock.latest
        clock.follow(self)
    }

    /// Some view shows the surface.
    public var isShowing: Bool { !showing.isEmpty }

    /// `view` shows the surface, or stopped showing it. Shown again after ticks it sat out,
    /// the surface reads the clock at once.
    public func setShowing(_ isShowing: Bool, by view: String) {
        if isShowing {
            guard showing.insert(view).inserted else { return }
            clockTicked()
        } else {
            showing.remove(view)
        }
    }

    /// Tests: no view shows the surface (a hosted list a test dropped never said it left).
    func hideAll() { showing.removeAll() }

    fileprivate func clockTicked() {
        guard isShowing, now != clock.latest else { return }
        now = clock.latest
    }
}
