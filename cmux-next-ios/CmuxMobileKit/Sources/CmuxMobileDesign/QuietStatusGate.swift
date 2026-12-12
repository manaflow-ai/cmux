import Foundation
import Observation

/// When a dropped connection may say so on screen: nothing while it is down
/// for less than ``threshold`` (a blip on a phone network, a reattach after
/// the app comes back), then one quiet line in the page's top toast. The cached
/// screen (terminal frame, chat rows, list rows) stays on screen the whole
/// time; this only decides when the small status line appears.
///
/// Leo, 2026-11-12, on LTE: "wack reconnection state / just show the cache".
@MainActor
@Observable
public final class QuietStatusGate {
    /// How long a connection is down before its line shows.
    public static let threshold: Duration = .seconds(10)

    /// The line may show now (down for at least `delay`).
    public private(set) var isShown = false
    @ObservationIgnored public let delay: Duration
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private var down = false
    @ObservationIgnored private var pending: Task<Void, Never>?

    public init(delay: Duration = QuietStatusGate.threshold, clock: any Clock<Duration> = ContinuousClock()) {
        self.delay = delay
        self.clock = clock
    }

    /// The connection is down (true) or back (false). Repeating `true` keeps
    /// the first instant: a reattach that retries does not restart the wait.
    public func update(down: Bool) {
        guard down else {
            self.down = false
            pending?.cancel()
            pending = nil
            if isShown { isShown = false }
            return
        }
        guard pending == nil, !isShown else { return }
        if delay <= .zero {
            isShown = true
            return
        }
        self.down = true
        let delay = delay
        let clock = clock
        // An intentional, bounded UI delay on the injected clock (not a sync wait).
        pending = Task { [weak self] in
            do { try await clock.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled, self.down else { return }
            self.pending = nil
            self.isShown = true
        }
    }
}

/// How long a dropped link waits before its top toast says so (Aziz, 2026-12-04: a Mac app restart
/// links again in 2-3 s, yet "Reconnecting…" showed each time). A reconnect the link keeps trying
/// ("Connecting…", "Reconnecting…") shows only once the link has been down for ``delay``; a link
/// back within it shows nothing, not even "Connected". What does not wait: a hard failure (the Mac
/// offline or signed out, a refusal) and a send the person is waiting on. A page's top toast (a
/// terminal's or a chat's connection line, ``QuietStatusGate`` with this delay) waits the same when
/// it carries Retry: a blip shows nothing anywhere. A state with nothing to tap still waits the
/// shared quiet bound (``QuietStatusGate/threshold``; docs/handbook/
/// connection-state-with-no-action-or-bound.md in cmuxterm-hq).
public enum LinkNoticeGrace {
    /// About 3-4 s: past a Mac app restart's 2-3 s relink.
    public static let delay: Duration = .milliseconds(3500)

    /// How much longer a reconnect's toast waits after the link has been down for `downFor`
    /// (zero: it shows now).
    public static func remaining(downFor: Duration) -> Duration {
        max(.zero, delay - downFor)
    }
}
