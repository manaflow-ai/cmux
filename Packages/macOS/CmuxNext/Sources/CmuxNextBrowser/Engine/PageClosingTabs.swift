import CmuxNextCompat
import CmuxNextWakeups

/// Browser tabs whose page decides a person's close now (a live Chromium page runs its
/// beforeunload first, `BrowserUserClosing`): the tab stays in its strip until Chromium closes
/// the page, usually within a renderer round trip. While it does, a quick next Cmd-W closes the
/// next tab (the app's `TabCloseGuard.cmdWTarget`), not the same tab again, whose close
/// would only answer "still closing". Once the page asks ("Leave site?") the tab leaves this set:
/// the question is the person's, and a Cmd-W on the tab then shows it, as before.
///
/// A page that never decides (a hung renderer: no question, never gone) leaves the set after ``limit``: before, it
/// stayed for good and every later Cmd-W skipped its tab and closed the next one. The limit is read in ``contains(_:)``,
/// so it costs no timer.
///
/// One tab closed alone whose page cannot ask (``canAsk``: Chromium shows the question only to a page a person used)
/// does not stay in its strip for that round trip (``hide(_:lift:restore:)``): it leaves in the key's turn, a pane it
/// empties with it, and the page closes out of sight. The page's own close lifts the hide as it closes the tab. A tab
/// whose page can ask stays in place until its page answers, as before: Chromium does not say whether a page has a
/// beforeunload handler before it runs it. Should a hidden page ask after all (activation from a source the host does
/// not see), or come forward, its tab is back first, the same page at its place; so it is after ``limit`` of silence.
///
/// A pane that such a tab empties still shows the tab's page while it leaves: its neighbours move into its room over it
/// for a few frames. Its page is asked once the pane is gone (``askOncePaneIsGone(_:_:)``): asked in the key's turn, the
/// page had closed before its pane left, and the pane showed its page area emptied for a frame (film of 2026-12-08).
@MainActor
public final class PageClosingTabs {
    /// A tab out of its strip while its page decides.
    private struct Hidden {
        let lift: @MainActor () -> Void
        let restore: @MainActor () -> Void
        let silence: DemandTimer
        let since: ContinuousClock.Instant
    }

    private var watches: [String: Task<Void, Never>] = [:]
    /// When each tab's page began deciding.
    private var began: [String: ContinuousClock.Instant] = [:]
    private var hidden: [String: Hidden] = [:]
    /// A tab that left with the pane it emptied: its page is asked once that pane is gone.
    private struct Waiting {
        let token: UInt64
        let ask: @MainActor () -> Void
        let bound: DemandTimer
        let since: ContinuousClock.Instant
    }
    private var waiting: [String: Waiting] = [:]
    private var waits: UInt64 = 0
    /// The clock ``limit`` is measured on (tests inject one).
    private let now: () -> ContinuousClock.Instant
    private let journal: ((_ id: String, _ event: String) -> Void)?
    /// Times a hidden tab's ``limit`` of silence; a test sets its own before the first hide.
    public var clock: any Clock<Duration> = ContinuousClock()
    /// Whether `page` could show "Leave site?" for a person's close (``BrowserUserClosing/userCloseCanAsk``): only a
    /// tab whose page cannot is hidden (``hide(_:lift:restore:)``). A page that does not say can. Tests pass their own.
    public var canAsk: @MainActor (any BrowserTab) -> Bool = { ($0 as? any BrowserUserClosing)?.userCloseCanAsk ?? true }
    /// The longest a tab stays in this set: a renderer round trip is milliseconds, so a page still silent after two
    /// seconds is hung, and its tab is the next Cmd-W's again.
    public static let limit: Duration = .seconds(2)
    /// The longest a page whose pane is leaving waits to be asked (``askOncePaneIsGone(_:_:)``): a pane's close shows
    /// within a few frames, so a pane still there after this draws no frames (a window nobody sees), and its page
    /// closes without it.
    public static let paneWait: Duration = .milliseconds(500)

    /// No tab closing. `journal` gets each hidden tab's `page-close hidden`, `lifted` and `restored by=` row, and
    /// `waits-for-pane` and `asked by=gone|limit|again` for a page that waits for its pane.
    public init(now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }, journal: ((_ id: String, _ event: String) -> Void)? = nil) {
        self.now = now
        self.journal = journal
    }

    /// The page of tab `id` began deciding its close.
    ///
    /// - Parameter id: The tab.
    /// - Parameter page: Its page; the tab leaves the set once the page asks or goes away.
    public func begin(_ id: String, page: any BrowserTab) {
        watches[id]?.cancel()
        began[id] = now()
        // task-owner: this set (cancelled on end or a new begin); event driven (Observation), ends
        // when the page asks or goes away.
        watches[id] = Task { [weak self, weak page] in
            for await asks in ObservationStream({ page.map { $0.pendingPrompts.contains { $0.kind.isBeforeUnload } } ?? true }) where asks {
                break
            }
            guard !Task.isCancelled else { return }
            self?.watches[id] = nil
            self?.began[id] = nil
            self?.bringBack(id, by: page == nil ? "gone" : "ask")
        }
    }

    /// Tab `id`, whose page began deciding (``begin(_:page:)``) and cannot ask (``canAsk``), left its strip for it.
    ///
    /// - Parameter lift: Ends the hide as the tab's close proceeds in the same turn (``heard(_:from:)`` with the page's
    ///   own close, ``end(_:)``).
    /// - Parameter restore: Puts the tab back at its place: its page asks or comes forward after all, or said nothing
    ///   for ``limit``.
    public func hide(_ id: String, lift: @escaping @MainActor () -> Void, restore: @escaping @MainActor () -> Void) {
        hidden[id]?.silence.cancel()
        let silence = DemandTimer(owner: "browser.page-close-hide", clock: clock)
        hidden[id] = Hidden(lift: lift, restore: restore, silence: silence, since: .now)
        journal?(id, "page-close hidden")
        silence.schedule(after: Self.limit) { @MainActor [weak self] in self?.bringBack(id, by: "limit") }
    }

    /// Tab `id` left with the pane it emptied, and that pane still shows the tab's page while it leaves. `ask`, which
    /// asks the page to close (and so takes it off the screen), waits until ``paneIsGone(_:)``, and for ``paneWait``
    /// at the longest; it runs one time, in a turn of its own. A second wait for `id` asks the first one's page first.
    public func askOncePaneIsGone(_ id: String, _ ask: @escaping @MainActor () -> Void) {
        askNow(id, by: "again")
        waits &+= 1
        let token = waits, bound = DemandTimer(owner: "browser.page-close-pane", clock: clock)
        waiting[id] = Waiting(token: token, ask: ask, bound: bound, since: .now)
        journal?(id, "page-close waits-for-pane")
        bound.schedule(after: Self.paneWait) { @MainActor [weak self] in self?.askNow(id, token, by: "limit") }
    }

    /// The pane tab `id` emptied is gone (the frame that shows its close is committed): its page is asked now, in the
    /// next turn, never inside the pass that took the pane away. Nothing when `id` does not wait.
    public func paneIsGone(_ id: String) {
        guard let entry = waiting[id] else { return }
        let token = entry.token
        entry.bound.schedule(after: .zero) { @MainActor [weak self] in self?.askNow(id, token, by: "gone") }
    }

    /// Whether the page of tab `id` still waits for its pane to go.
    public func waitsForPane(_ id: String) -> Bool { waiting[id] != nil }

    /// `token` nil: whichever wait `id` has. A deadline that fired before a newer wait took its place asks nothing.
    private func askNow(_ id: String, _ token: UInt64? = nil, by cause: String) {
        guard let entry = waiting[id], token == nil || entry.token == token else { return }
        waiting[id] = nil
        entry.bound.cancel()
        journal?(id, "page-close asked by=\(cause) ms=\(Self.milliseconds(since: entry.since))")
        entry.ask()
    }

    /// Whether tab `id` is out of its strip while its page decides.
    public func hides(_ id: String) -> Bool { hidden[id] != nil }

    /// Whether any tab is: only then does a page's request need its tab looked up for ``heard(_:from:)``.
    public var hidesAny: Bool { !hidden.isEmpty }

    /// What the page of tab `id` asks the app for, before the app looks the tab up: a hidden tab is not in the visible
    /// records. Its own close ends the hide, for the tab's close that follows in this turn; a page that comes forward
    /// (as it asks "Leave site?") has its tab back first.
    public func heard(_ intent: BrowserTabIntent, from id: String) {
        switch intent {
        case .close: end(id)
        case .activate: bringBack(id, by: "activate")
        default: break
        }
    }

    private func bringBack(_ id: String, by cause: String) {
        guard let entry = hidden.removeValue(forKey: id) else { return }
        entry.silence.cancel()
        journal?(id, "page-close restored by=\(cause) ms=\(Self.milliseconds(since: entry.since))")
        entry.restore()
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int64 {
        let stayed = (ContinuousClock.now - start).components
        return stayed.seconds * 1_000 + stayed.attoseconds / 1_000_000_000_000_000
    }

    /// Whether `page` asks the person its beforeunload question ("Leave site?") now: a tab hidden while
    /// its page decides comes back then.
    public static func asksPerson(_ page: any BrowserTab) -> @MainActor @Sendable () -> Bool {
        { [weak page] in page?.pendingPrompts.contains { $0.kind.isBeforeUnload && !$0.isResolved } ?? false }
    }

    /// Whether tab `id`'s page is still deciding a close no question shows for.
    public func contains(_ id: String) -> Bool {
        guard watches[id] != nil, let start = began[id] else { return false }
        return now() - start < Self.limit
    }

    /// Tab `id` left its strip (closed) or its close is over. A hidden tab's hide is lifted: the close that calls this
    /// takes the tab out again in the same turn.
    public func end(_ id: String) {
        watches.removeValue(forKey: id)?.cancel()
        began[id] = nil
        guard let entry = hidden.removeValue(forKey: id) else { return }
        entry.silence.cancel()
        journal?(id, "page-close lifted ms=\(Self.milliseconds(since: entry.since))")
        entry.lift()
    }

    nonisolated deinit {}
}
