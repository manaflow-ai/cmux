import Foundation
#if canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
#endif

/// When a terminal's page claims its size on the Mac, it is on screen, settled and taking input
/// (`pageShown`), the app is in the foreground (`appActive`), and no app or system UI covers it.
/// The pure transitions run in `cmux-terminal-sizing` over the link FFI on iOS. The portable
/// package keeps the same value semantics when the iOS FFI is unavailable.
public struct TerminalSizeClaimDebounce<Instant: InstantProtocol>: Sendable where Instant.Duration == Duration {
    public static var defaultDelay: Duration {
        #if canImport(CmuxMobileLinkFFI)
        return .milliseconds(Int64(terminalSizeClaimDefaultDelayMs()))
        #else
        return .seconds(1)
        #endif
    }

    public let delay: Duration

    #if canImport(CmuxMobileLinkFFI)
    private var state: TerminalSizeClaimState
    private var origin: Instant?

    public var pageShown: Bool {
        get { state.pageShown }
        set { state.pageShown = newValue }
    }
    public var appActive: Bool {
        get { state.appActive }
        set { state.appActive = newValue }
    }
    public var covered: Bool {
        get { state.covered }
        set { state.covered = newValue }
    }
    public var obscured: Bool {
        get { state.obscured }
        set { state.obscured = newValue }
    }
    public var neighbour: Bool {
        get { state.neighbour }
        set { state.neighbour = newValue }
    }
    public var everShown: Bool { state.everShown }
    public var claims: Bool { state.claims }
    public var releaseAt: Instant? {
        guard let origin, let at = state.releaseAtNs else { return nil }
        return origin.advanced(by: .nanoseconds(at))
    }
    #else
    public var pageShown = false
    public var appActive = true
    public var covered = false
    public var obscured = false
    public var neighbour = false
    public private(set) var everShown = false
    public private(set) var claims = true
    public private(set) var releaseAt: Instant?
    #endif

    public init(delay: Duration = Self.defaultDelay) {
        self.delay = delay
        #if canImport(CmuxMobileLinkFFI)
        state = TerminalSizeClaimState(
            pageShown: false,
            appActive: true,
            covered: false,
            obscured: false,
            neighbour: false,
            everShown: false,
            claims: true,
            releaseAtNs: nil
        )
        origin = nil
        #else
        releaseAt = nil
        #endif
    }

    public var wanted: Bool { pageShown && appActive && !covered && !obscured }

    /// The session's new claim, if any, and when to call again.
    public mutating func update(at now: Instant) -> (claims: Bool?, recheck: Instant?) {
        #if canImport(CmuxMobileLinkFFI)
        let origin = self.origin ?? {
            self.origin = now
            return now
        }()
        let result = terminalSizeClaimUpdate(
            state: state,
            delayNs: Self.nanoseconds(delay),
            nowNs: Self.nanoseconds(origin.duration(to: now))
        )
        state = result.state
        let recheck = result.recheckAtNs.map { origin.advanced(by: .nanoseconds($0)) }
        return (result.claims, recheck)
        #else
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
        let at = appActive && (everShown || !neighbour) ? (releaseAt ?? now.advanced(by: delay)) : now
        guard now < at else {
            releaseAt = nil
            claims = false
            return (false, nil)
        }
        releaseAt = at
        return (nil, at)
        #endif
    }

    #if canImport(CmuxMobileLinkFFI)
    private static func nanoseconds(_ duration: Duration) -> Int64 {
        let components = duration.components
        let seconds = components.seconds
        if seconds > Int64.max / 1_000_000_000 { return Int64.max }
        if seconds < Int64.min / 1_000_000_000 { return Int64.min }
        return seconds * 1_000_000_000 + components.attoseconds / 1_000_000_000
    }
    #endif
}

/// Drives a `TerminalSizeClaimDebounce` with a clock. UIKit supplies page state; this class owns
/// only the injected clock, the bounded release task and the session callback.
@MainActor
public final class TerminalSizeClaimer<C: Clock> where C.Duration == Duration {
    private var debounce: TerminalSizeClaimDebounce<C.Instant>
    private let clock: C
    private let apply: @MainActor (Bool) -> Void
    private var pending: Task<Void, Never>?

    public init(clock: C, delay: Duration = TerminalSizeClaimDebounce<C.Instant>.defaultDelay, apply: @escaping @MainActor (Bool) -> Void) {
        self.clock = clock
        self.apply = apply
        debounce = TerminalSizeClaimDebounce(delay: delay)
        recheck()
    }

    public var claims: Bool { debounce.claims }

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

    /// Stops a pending release.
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
        let clock = clock
        pending = Task { [weak self] in
            do { try await clock.sleep(until: next, tolerance: nil) } catch { return }
            self?.recheck()
        }
    }
}
