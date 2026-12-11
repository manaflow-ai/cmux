public import AppKit
import CmuxNextWakeups

/// Closed New Tab pages on their way back to the spare pool (CmuxNextApp's `NewTabSparePool`). A pane drops a closed
/// tab's page in the close's turn; the pool gets it only when the tab's release comes, after the store's answer.
/// Between the two the page waits, and it never leaves its window.
///
/// Why it stays in the window: a WKWebView that joins a window from outside costs a 15-23 ms commit on the main
/// thread; a move between two views of one window costs about 1 ms (Cmd-T's adoption is that move, the other way). A
/// page that left the window had to come back at some turn: in the close's frame it dropped a frame on every Cmd-W
/// (R81), at the next quiet moment it left the pool with a spare in no window, and a Cmd-T before that moment paid
/// the attach in the key's turn. Chromium hands out a spare as it is (`SpareRenderProcessHostManagerImpl::MaybeTakeSpare`
/// checks that the host is initialized and was not used) and has no spare whose cost depends on what it did before.
///
/// Where it waits: where its pane left it, hidden (``keep(_:in:of:moving:)`` with `moving` false, then
/// ``released(_:in:of:)``). The move into the pool's parking view is one of a page nobody sees, and it was made in the
/// close's own turn: two layouts of the page there, and with the spare context that followed, 20 to 30 ms at the end
/// of the turn of a Close Tab key (47 to 57 ms against 26 before pages came back, 1,500 workspaces, 2026-12-08). Now
/// a close's turn and a release's turn move nothing and lay nothing out; ``next(in:of:)`` moves one page, in a turn
/// its caller picks (the pool: a turn at rest, its warm, or a New Tab key that finds no page ready). Two pages move
/// at once, since they would leave the window otherwise: the page of a pane that goes away (`moving` true), and a
/// page its pane still shows when its release comes (the pane's only tab, a tab closed from elsewhere): that pane
/// takes its content out of the window next and asks nobody.
@MainActor
public final class AgentPaneSpareReturns {
    private struct Waiting {
        weak var view: AgentPaneView?
        let since: ContinuousClock.Instant
        /// Its tab's release came and the pool took it back: it waits for ``next(in:of:)``, with no deadline.
        var released = false
    }

    /// What was done to the closed pages since this was made. Always counted (a release build too): tests and
    /// `debug.new_tab` read what a close's own turn moved.
    public struct Counts: Equatable, Sendable {
        /// Pages a close noted and left where they were: nothing moved in the close's turn.
        public var noted = 0
        /// Pages moved into the parking view in a close's own turn: their pane went away, or still showed them when
        /// their release came.
        public var movedNow = 0
        /// Releases the pool took: each page then waits for its turn.
        public var released = 0
        /// Pages that ``next(in:of:)`` handed to the pool, and those among them it moved into the parking view.
        public var settled = 0, movedAtSettle = 0
        /// Pages closed in place of a return: used, or out of the window, by the time their turn came.
        public var left = 0

        public init() {}
    }

    public private(set) var counts = Counts()

    private var waiting: [Waiting] = []
    /// Ends the wait of a page whose tab's release never comes. Without it a waiting page left the parking only at
    /// the next keep or warm, and a pool with its spare made never warmed: such a page drew in the parking, out of
    /// sight and with no tab, until the app quit.
    private let expiry = DemandTimer(owner: "AgentPaneSpareReturns.expire")

    public init() {}

    /// Whether `view` waits here for its tab's release (``AgentPageLiveness``).
    public func holds(_ view: AgentPaneView) -> Bool { waiting.contains { $0.view === view } }

    /// A closed tab's page waits for its tab's release, when it and `parking` are in `window`. `moving` (its pane goes
    /// away): it moves into `parking` now, one move inside the window. Otherwise nothing moves: it stays where its
    /// pane left it, hidden, and a page asked about again keeps its deadline. False (and no move) for a page of
    /// another window or a parking view that is not in `window`: that page leaves its window.
    public func keep(_ view: AgentPaneView, in parking: NSView, of window: NSWindow?, moving: Bool = true) -> Bool {
        expire(after: Self.limit, in: parking)
        guard let window, view.window === window, parking.window === window else { return false }
        let held = waiting.first { $0.view === view }
        yieldKeyboard(of: view, in: window)
        if moving, view.superview !== parking {
            parking.addSubview(view)
            counts.movedNow += 1
        }
        if moving || held == nil {
            waiting.removeAll { $0.view == nil || $0.view === view }
            waiting.append(Waiting(view: view, since: .now, released: held?.released ?? false))
            if !moving { counts.noted += 1 }
        }
        scheduleExpiry(in: parking)
        return true
    }

    /// One deadline for the oldest page whose release has not come; none while no such page waits.
    private func scheduleExpiry(in parking: NSView) {
        guard let oldest = waiting.filter({ !$0.released && $0.view != nil }).map(\.since).min() else { return expiry.cancel() }
        let due = max(.zero, Self.limit - (ContinuousClock.now - oldest)) + .milliseconds(10)
        // wakeup-allow: a closed New Tab page waits for its tab's release; once per waiting page, none while nothing waits.
        expiry.schedule(after: due) { @MainActor [weak self, weak parking] in
            guard let self, let parking else { return }
            expire(after: Self.limit, in: parking)
        }
    }

    /// The tab's release came and the pool takes `view` back: true when it is in `parking`, or in a pane of `window`.
    /// A page its pane already hid (the close's turn dropped it) does not move and is not laid out here: this is a
    /// close's own turn, or a release's. It waits where it is, with no deadline, for ``next(in:of:)``. A page its pane
    /// still shows (the release came before the pane dropped it) moves into `parking` now, one move inside the
    /// window: its pane removes its content next, and a page that only waited there left the window then, held by
    /// nothing, and was closed where the pool had taken it back. It holds the keyboard no more. False for a page of
    /// another window or of none: the pool holds no spare that a Cmd-T would attach to the window in the key's turn.
    public func released(_ view: AgentPaneView, in parking: NSView, of window: NSWindow?) -> Bool {
        let held = waiting.first { $0.view === view }
        waiting.removeAll { $0.view == nil || $0.view === view }
        defer { scheduleExpiry(in: parking) }
        if view.superview !== parking {
            guard let window, view.window === window, parking.window === window else { return false }
            yieldKeyboard(of: view, in: window)
            if !view.isHidden {
                parking.addSubview(view)
                counts.movedNow += 1
            }
        }
        waiting.append(Waiting(view: view, since: held?.since ?? .now, released: true))
        counts.released += 1
        return true
    }

    /// How many pages wait for ``next(in:of:)``, `view` not counted: the pool counts them against its room, since
    /// they are not in its queue yet.
    public func pending(besides view: AgentPaneView? = nil) -> Int {
        waiting.count(where: { $0.released && $0.view != nil && $0.view !== view })
    }

    /// The oldest page whose release came, now in `parking` (one move inside the window when it waited in its pane),
    /// for the pool to make a spare of; it waits no more. It keeps the size it had in its pane: the pool's next fit at
    /// rest sizes it with the parking view, as every spare (``AgentPaneParkedSpares``). A page that a person used
    /// while it waited, that is a chat by now, or that is no longer in `window` is closed here in its place, and the
    /// next one is looked at. Nil when none waits.
    public func next(in parking: NSView, of window: NSWindow?) -> AgentPaneView? {
        while let index = waiting.firstIndex(where: { $0.released }) {
            guard let view = waiting.remove(at: index).view else { continue }
            guard let window, view.window === window, parking.window === window, !view.model.userTouched, view.model.newTab != nil else {
                closed(view)
                continue
            }
            if view.superview !== parking {
                yieldKeyboard(of: view, in: window)
                parking.addSubview(view)
                counts.movedAtSettle += 1
            }
            view.autoresizingMask = [.width, .height]
            counts.settled += 1
            return view
        }
        return nil
    }

    /// The pool does not take `view` after all (no room by its turn, memory pressure): it leaves the window and is
    /// closed, as a page that ``next(in:of:)`` found used.
    public func closed(_ view: AgentPaneView) {
        view.removeFromSuperview()
        view.close()
        counts.left += 1
    }

    /// A page out of sight never holds the keyboard (as `AgentPageRetirer`'s parking): the removal from the window
    /// that these moves replace took it away too. Without this, keys go into a hidden spare, and the next Cmd-T shows it.
    private func yieldKeyboard(of view: AgentPaneView, in window: NSWindow) {
        if let responder = window.firstResponder as? NSView, responder.isDescendant(of: view) { window.makeFirstResponder(nil) }
    }

    /// How long a kept page waits for its tab's release before it leaves the window.
    public static let limit: Duration = .seconds(2)

    /// A page kept more than `limit` ago whose release never came (or whose pane went away with a tab that lives on)
    /// leaves the window, as a dropped page did before: out of `parking`, or out of the pane it waited in, hidden. One
    /// that its pane shows again stays. A page whose release came has no deadline.
    public func expire(after limit: Duration, in parking: NSView) {
        let now = ContinuousClock.now
        var ended = 0
        waiting.removeAll { entry in
            guard let view = entry.view else { return true }
            guard !entry.released, now - entry.since > limit else { return false }
            if view.superview === parking || view.isHidden { view.removeFromSuperview() }
            ended += 1
            return true
        }
        scheduleExpiry(in: parking)
        if ended > 0 { onExpired?() }
    }

    /// Drops and closes every waiting return immediately (pool teardown or memory pressure).
    public func dropAll(in parking: NSView) {
        expiry.cancel()
        let dropped = waiting
        waiting.removeAll()
        for entry in dropped {
            guard let view = entry.view else { continue }
            if view.superview === parking || view.isHidden { view.removeFromSuperview() }
            view.close()
        }
    }

    /// A wait ended with no release: the page left the window, and its owner (the tab, if it lives on) or the
    /// page census decides what becomes of it.
    public var onExpired: (@MainActor () -> Void)?
}
