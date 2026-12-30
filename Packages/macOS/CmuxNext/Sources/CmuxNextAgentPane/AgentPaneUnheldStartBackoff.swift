import Foundation

/// The relay's back-off for a pane no workspace holds. Its `session/new` that names no folder has no
/// start folder to fill (``AcpmuxPathPolicy/noStartFolderReason``: no workspace folder and no
/// agent-home), so it is refused. A page that asks again on its own got the same refusal every few
/// seconds with no end: one pane on one Mac asked about 13.9k times in four days, each answer two
/// error lines in the app's journal, which read as a broken chat relay on every launch.
///
/// The answer stays the same and immediate (the page decides what to show), but only the first
/// refusal of each back-off window is logged. The window doubles from ``firstWait`` to
/// ``longestWait``; a workspace that holds the pane, or a start that passes, ends the back-off.
/// The count answered unlogged is handed back with the next logged refusal, so the journal still
/// says how often the page asked.
struct AgentPaneUnheldStartBackoff: Equatable {
    static let firstWait: Duration = .seconds(2)
    static let longestWait: Duration = .seconds(300)

    /// Refusals logged since the back-off began.
    private(set) var logged = 0
    /// Refusals answered unlogged since the last logged one.
    private(set) var unlogged = 0
    /// The end of the window; nil while there is no back-off.
    private(set) var until: ContinuousClock.Instant?

    /// The window after the `count`th logged refusal.
    static func window(after count: Int) -> Duration {
        guard count > 0 else { return .zero }
        let doubled = firstWait * (1 << min(count - 1, 16))
        return min(doubled, longestWait)
    }

    /// Whether a no-folder start refused now is logged: always while a workspace holds the pane
    /// (`held`, which also ends the back-off) or once the window ended. A start inside the window is
    /// counted, and its refusal goes unlogged.
    mutating func logs(held: Bool, now: ContinuousClock.Instant) -> Bool {
        if held {
            self = Self()
            return true
        }
        guard let until, now < until else { return true }
        unlogged += 1
        return false
    }

    /// A logged no-folder refusal: the next window begins. Returns how many went unlogged before it.
    mutating func refused(now: ContinuousClock.Instant) -> Int {
        logged += 1
        until = now + Self.window(after: logged)
        defer { unlogged = 0 }
        return unlogged
    }

    /// A start that passed: no back-off.
    mutating func started() {
        self = Self()
    }
}
