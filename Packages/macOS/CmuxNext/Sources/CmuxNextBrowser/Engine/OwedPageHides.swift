import CmuxNextWakeups

/// The hide of a browser page that waits for the pane still showing it.
///
/// A switch away from a browser tab hides its page at once: the content lifecycle conceals it when the pane withdraws
/// the tab, before the pane knows whether it keeps that tab's view on screen until the next tab's first frame (its
/// paint hold). Kept, the view then showed the tab's toolbar and address over an emptied page area for the length of
/// the hold, up to half a second. The pane withdraws the tab inside ``owing(_:limit:_:)``, so the hide asked for there
/// (``hide(_:_:)``) is owed, and settles it once the next tab is in (``settle(_:while:until:)``): in the same turn when
/// nothing keeps the view, with the kept view's leaving when a hold does, and after `limit` once nothing keeps the view
/// any more (a run of switches hands the hold on, and the kept toolbar with it, for longer than one limit: the page
/// stays under it). A tab shown again owes nothing (``shown(_:)``). No page is shown by this type: a hide is only ever
/// applied later, once.
public final class OwedPageHides {
    private struct Owed {
        let id: UInt64
        let hide: () -> Void
        let bound: DemandTimer
        let limit: Duration
        let since: ContinuousClock.Instant
        /// Whether the view that shows the page is still kept on screen when the bound fires (``settle(_:while:until:)``).
        var kept: (() -> Bool)?
    }

    /// The tab a pane is withdrawing now, and how long its page's hide may stay owed.
    private var withdrawing: (key: String, limit: Duration)?
    private var owed: [String: Owed] = [:]
    private var ids: UInt64 = 0
    private let journal: ((_ key: String, _ event: String) -> Void)?
    /// Times the bound; a test sets its own before the first hide.
    public var clock: any Clock<Duration> = ContinuousClock()

    /// `journal`: one row when a hide becomes owed, one each time its bound passes with its view still kept
    /// (`page-hide kept`) and one when it is applied (`by=` what applied it, `ms=` how long the page stayed), for the
    /// frame checks of a running app.
    public init(journal: ((_ key: String, _ event: String) -> Void)? = nil) {
        self.journal = journal
    }

    /// Whether `key`'s page still shows with its hide owed.
    public func owes(_ key: String) -> Bool { owed[key] != nil }
    /// Whether a page whose key `matches` still shows with its hide owed (the page a pane's browser view shows).
    public func owes(where matches: (String) -> Bool) -> Bool { owed.keys.contains(where: matches) }

    /// Runs `body`; a hide of `key`'s page asked for inside it is owed, not applied, and applied `limit` later at
    /// the latest. Nil: `body` runs as a plain call.
    public func owing<T>(_ key: String?, limit: Duration, _ body: () throws -> T) rethrows -> T {
        let outer = withdrawing
        withdrawing = key.map { (key: $0, limit: limit) }
        defer { withdrawing = outer }
        return try body()
    }

    /// Hides `key`'s page with `hide`: now, or owed when the pane withdrawing the tab asked for that.
    public func hide(_ key: String, _ hide: @escaping () -> Void) {
        owed[key] = nil // a hide asked for again takes the place of the one owed
        guard let withdrawing, withdrawing.key == key else { return hide() }
        ids &+= 1
        let id = ids
        let bound = DemandTimer(owner: "browser.owed-page-hide", clock: clock)
        owed[key] = Owed(id: id, hide: hide, bound: bound, limit: withdrawing.limit, since: .now)
        journal?(key, "page-hide owed")
        bound.schedule(after: withdrawing.limit) { @MainActor [weak self] in self?.apply(key, id, by: "limit") }
    }

    /// `key`'s tab shows again: its page stays, and nothing is owed for it.
    public func shown(_ key: String) {
        guard owed.removeValue(forKey: key) != nil else { return }
        journal?(key, "page-hide dropped")
    }

    /// Settles what is owed for `key`, after the pane showed its next tab. `wait` is handed the hide and says whether
    /// something still shows the page's view and will run it when that view leaves (a paint hold that keeps it);
    /// false: the hide is applied here. `kept` is asked when the bound fires: true while that view is still kept on
    /// screen. A run of switches hands the hold to each next tab, and the kept toolbar with it, for longer than one
    /// limit; the hide applied at the bound left that toolbar over an emptied page until the run ended (film of
    /// 2026-12-08: seven switches 90 ms apart, 28 refreshes). Kept, the hide stays owed one more limit; a hold that was
    /// cancelled keeps nothing and drops the hide it was handed, so the bound applies it.
    public func settle(_ key: String, while kept: (() -> Bool)? = nil, until wait: (@escaping () -> Void) -> Bool) {
        guard let entry = owed[key] else { return }
        let id = entry.id
        guard wait({ [weak self] in self?.apply(key, id, by: "hold") }) else { return apply(key, id, by: "settle") }
        owed[key]?.kept = kept
        // Counted again from here: the hold that keeps the view began in this turn, and its own limit ends it first.
        arm(key, id)
    }

    private func arm(_ key: String, _ id: UInt64) {
        guard let entry = owed[key], entry.id == id else { return }
        entry.bound.schedule(after: entry.limit) { @MainActor [weak self] in self?.bounded(key, id) }
    }

    /// The bound of hide `id` passed: applied, unless the view that shows the page is still kept on screen.
    private func bounded(_ key: String, _ id: UInt64) {
        guard let entry = owed[key], entry.id == id else { return }
        guard entry.kept?() == true else { return apply(key, id, by: "limit") }
        journal?(key, "page-hide kept")
        arm(key, id)
    }

    private func apply(_ key: String, _ id: UInt64, by cause: String) {
        guard let entry = owed[key], entry.id == id else { return } // shown again, or a newer hide took its place
        owed[key] = nil
        entry.bound.cancel()
        if let journal {
            let stayed = (ContinuousClock.now - entry.since).components
            journal(key, "page-hide applied by=\(cause) ms=\(stayed.seconds * 1_000 + stayed.attoseconds / 1_000_000_000_000_000)")
        }
        entry.hide()
    }
}
