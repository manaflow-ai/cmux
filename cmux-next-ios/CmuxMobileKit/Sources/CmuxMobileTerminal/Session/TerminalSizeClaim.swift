import Foundation

/// When a terminal's page claims its size on the Mac (cmux-next-ios/PROTOCOL.md,
/// "Terminal size claims"): only while the person looks at it. The page is on
/// screen, settled and taking input (`pageShown`), the app is in the
/// foreground (`appActive`), nothing of the app covers it (`covered`: a sheet,
/// the terminal's own chat face) and nothing of the system does (`obscured`:
/// the app switcher, Control Center, a system alert, the app lock). Pure:
/// states and instants in, a change for the session and the next instant to
/// look again out.
///
/// Leaving the page (back, another tab, the grid, a sheet, the app switcher)
/// releases after `delay`, so switching away and back quickly never resizes
/// the Mac's pane twice. The app going to the background (another app, the
/// lock screen) releases at once, so the Mac's pane gets its own size back
/// (Leo, 2026-11-12: "if I do completely switch away, I want to be gone"). So
/// does a page beside the active one (`neighbour`) that was never shown: a
/// tab nobody opened never resizes the Mac's pane. Coming back claims at
/// once; the page from before holds until the reclaim's replay, so the Mac's
/// wider grid is never painted (`TerminalViewController.appActiveChanged`).
public struct TerminalSizeClaimDebounce<Instant: InstantProtocol>: Sendable where Instant.Duration == Duration {
    public static var defaultDelay: Duration { .seconds(1) }

    public let delay: Duration
    public var pageShown = false
    public var appActive = true
    public var covered = false
    /// The system's UI is over the app in the foreground (the app switcher,
    /// Control Center, Notification Center, a system alert or Face ID) or the
    /// app lock covers it.
    public var obscured = false
    /// A live page beside the active one (the horizontal tabs' warm
    /// neighbours), not the page the person opened.
    public var neighbour = false
    /// The page was wanted once: a page shown and then left waits `delay`.
    public private(set) var everShown = false
    /// What the session was last told. A session starts claiming.
    public private(set) var claims = true
    /// When a pending release goes out.
    public private(set) var releaseAt: Instant?

    public init(delay: Duration = .seconds(1)) {
        self.delay = delay
    }

    public var wanted: Bool { pageShown && appActive && !covered && !obscured }

    /// The states at `now`: the session's new claim (nil: unchanged) and
    /// when to call again (nil: nothing changes without a new state).
    public mutating func update(at now: Instant) -> (claims: Bool?, recheck: Instant?) {
        if wanted {
            everShown = true
            releaseAt = nil
            guard !claims else { return (nil, nil) }
            claims = true
            return (true, nil)
        }
        guard claims else {
            releaseAt = nil
            return (nil, nil)
        }
        // The page left (or a sheet or the system's UI covers it): `delay`.
        // The app left the foreground, or a neighbour never shown: now.
        let at = appActive && (everShown || !neighbour) ? (releaseAt ?? now.advanced(by: delay)) : now
        guard now < at else {
            releaseAt = nil
            claims = false
            return (false, nil)
        }
        releaseAt = at
        return (nil, at)
    }
}

/// Drives a `TerminalSizeClaimDebounce` with a clock: feed it the page's
/// states; it tells the session through `apply`.
@MainActor
public final class TerminalSizeClaimer<C: Clock> where C.Duration == Duration {
    private var debounce: TerminalSizeClaimDebounce<C.Instant>
    private let clock: C
    private let apply: @MainActor (Bool) -> Void
    private var pending: Task<Void, Never>?

    public init(clock: C, delay: Duration = .seconds(1), apply: @escaping @MainActor (Bool) -> Void) {
        self.clock = clock
        self.apply = apply
        debounce = TerminalSizeClaimDebounce(delay: delay)
        // A session starts claiming; a page that is never shown gives it up
        // after the delay (its page's appearance sets it shown first).
        recheck()
    }

    public var claims: Bool { debounce.claims }

    /// DIAG: the debounce's state.
    public var diagState: String {
        func b(_ v: Bool) -> String { v ? "1" : "0" }
        var parts: [String] = []
        parts.append("ps" + b(debounce.pageShown))
        parts.append("aa" + b(debounce.appActive))
        parts.append("cv" + b(debounce.covered))
        parts.append("ob" + b(debounce.obscured))
        parts.append("nb" + b(debounce.neighbour))
        parts.append("es" + b(debounce.everShown))
        parts.append("cl" + b(debounce.claims))
        parts.append("pend" + b(pending != nil))
        return parts.joined(separator: ",")
    }

    public func set(pageShown: Bool) {
        guard debounce.pageShown != pageShown else { return }
        debounce.pageShown = pageShown
        recheck()
    }

    public func set(appActive: Bool) {
        guard debounce.appActive != appActive else { return }
        debounce.appActive = appActive
        recheck()
    }

    public func set(covered: Bool) {
        guard debounce.covered != covered else { return }
        debounce.covered = covered
        recheck()
    }

    public func set(obscured: Bool) {
        guard debounce.obscured != obscured else { return }
        debounce.obscured = obscured
        recheck()
    }

    public func set(neighbour: Bool) {
        guard debounce.neighbour != neighbour else { return }
        debounce.neighbour = neighbour
        recheck()
    }

    /// Stops a pending release (the page went away for good).
    public func cancel() {
        pending?.cancel()
        pending = nil
    }

    private func recheck() {
        let (change, next) = debounce.update(at: clock.now)
        pending?.cancel()
        pending = nil
        if let change { apply(change) }
        guard let next else { return }
        // An intentional, bounded delay on the injected clock (the release
        // debounce), not a synchronization wait.
        let clock = clock
        pending = Task { [weak self] in
            do { try await clock.sleep(until: next, tolerance: nil) } catch { return }
            self?.recheck()
        }
    }
}
