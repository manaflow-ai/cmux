import Foundation

/// What a tab the person closed looked like when it closed, kept for Reopen Closed Tab (tab-close/reopen-in-turn).
///
/// Reopen Closed Tab showed nothing until the daemon answered: the key's turn ended with the strip as it was, the
/// tab arrived a round trip later with its address as its title, and the pane kept another tab's content under it
/// for those frames. The daemon's closed record does not say what the tab looked like (no title, no engine, no
/// terminal), and the app knew it a moment before: it closed the tab itself.
///
/// So the store keeps the last record of each daemon tab a close takes out, a bounded list. A reopen of the closed
/// item that names such a tab shows a stand-in made from that record in the caller's turn
/// (`ReopenedTabCommand`): the same title, icon, kind and address or folder. The daemon reopens a tab
/// under its own id, so the `tab-added` that carries the kept tab id is that stand-in's tab, by identity and not by
/// a guess, and the stand-in gives way to it in that apply (``ProvisionalTab/matched(_:in:)``).
///
/// Which kept record is a closed item's: the item names its pane and its kind (and a browser tab's address, a page
/// tab's page), not its tab id. Among the kept records of that pane and kind the one closed nearest in time to the item is taken, of two
/// equally near the one closed last (Reopen Closed Tab takes the newest item first). A tab
/// closed by another client, in an earlier run of the app, or longer ago than the list holds has no kept record: its
/// reopen shows nothing early, as before.
public struct ClosedTabLook: Sendable {
    /// The closed tab's resource id (`tab_…`); a reopened tab comes back under it.
    public let tab: ResourceID
    /// The pane it closed in.
    public let pane: ResourceID?
    /// When the close took it out of the store, in milliseconds since 1970 (the closed item's clock on this Mac).
    public let closedAtMs: UInt64
    /// The tab's last record.
    public let snapshot: TabSnapshot
}

/// The store's state for ``ClosedTabLook``.
struct ClosedTabLooks {
    static let limit = 64
    /// The kept records, newest last, each tab once.
    var kept: [ClosedTabLook] = []
    /// The reopens that show a stand-in and are not answered: each create intent with the record it shows.
    var reopening: [(transaction: ClientTransactionID, look: ClosedTabLook)] = []
}

extension DaemonStore {
    /// Keeps the last record of `tab`, which a close just took out of `pane`. A close is applied again on every
    /// restore of the overlay until the daemon's records drop the tab: the last time counts, which is the nearest to
    /// the time the daemon gives its closed item.
    func keepLook(of tab: TabModel, closedIn pane: PaneModel) {
        guard let id = tab.resourceID else { return }
        let now = UInt64(exactly: (Date().timeIntervalSince1970 * 1000).rounded()) ?? 0
        closedLooks.kept.removeAll { $0.tab == id }
        closedLooks.kept.append(ClosedTabLook(tab: id, pane: pane.resourceID, closedAtMs: now, snapshot: tab.snapshot))
        if closedLooks.kept.count > ClosedTabLooks.limit { closedLooks.kept.removeFirst(closedLooks.kept.count - ClosedTabLooks.limit) }
    }

    /// The kept record of the tab that closed tab item `item` names, when this app closed it: of the item's pane and
    /// kind (and a browser tab's address, a page tab's page), the one closed nearest in time to the item, the newest of equals. Nil for an item of several
    /// tabs, for a tab that is listed again (its close was refused), and when nothing was kept. A page tab's item names
    /// its page and not what it showed (its route): the kept record says that, so only a page tab with a route is one.
    public func closedLook(of item: ClosedItem) -> ClosedTabLook? {
        let tabs = item.tabs
        guard item.kind == .tab, let pane = item.paneID, tabs.count == 1, let record = tabs.first else { return nil }
        let candidates = closedLooks.kept.filter { look in
            guard look.pane == pane, tab(idOrResource: look.tab.rawValue) == nil else { return false }
            // A page tab, whichever kind the daemon records it as (`conversation`, or `browser` on `about:blank`).
            if let page = record.page {
                let shown = look.snapshot.conversation
                return look.snapshot.kind == .conversation && shown?.page == page && shown?.route != nil
            }
            switch record.kind {
            case "terminal": return look.snapshot.kind == .pty
            case "browser": return look.snapshot.kind == .browser && look.snapshot.url == record.url
            default: return false
            }
        }
        return candidates.reversed().min { distance($0.closedAtMs, item.closedAtMs) < distance($1.closedAtMs, item.closedAtMs) }
    }

    private func distance(_ a: UInt64, _ b: UInt64) -> UInt64 { a > b ? a - b : b - a }

    /// A reopen shows `look` as the stand-in of create intent `transaction`: the record leaves the kept list, and the
    /// daemon's tab under its id is that intent's.
    public func reopens(_ look: ClosedTabLook, by transaction: ClientTransactionID) {
        closedLooks.kept.removeAll { $0.tab == look.tab }
        closedLooks.reopening.append((transaction, look))
    }

    /// What the reopened tab on `surface` shows of `look`'s tab until the daemon's records say it themselves.
    ///
    /// The name the person gave the tab: the daemon lists a reopened tab without it and renames it one event later
    /// (it makes the tab, then restores its details), so the tab that took the stand-in's cell showed the shell's own
    /// title for that event and the strip faded the name back in. The rename that follows carries the same name.
    ///
    /// A browser tab's title and icon, until its page reports its own: the daemon reopens a browser tab with neither,
    /// and the strip showed its address for the frames until the page loaded.
    func carry(_ look: ClosedTabLook, to surface: SurfaceID) {
        guard let tab = tabsBySurface[surface] else { return }
        if let name = look.snapshot.name, !name.isEmpty, tab.name?.isEmpty != false { tab.setName(name) }
        guard tab.kind == .browser else { return }
        let kept = look.snapshot.title
        if !kept.isEmpty, tab.titleText.isEmpty || tab.titleText == look.snapshot.url { tab.setTitle(kept, activity: nil) }
        if tab.faviconURL == nil { tab.faviconURL = look.snapshot.faviconURL }
    }

    /// The reopen of `transaction` was answered. `refused`: the tab stays closed, so its record is kept again.
    public func reopenAnswered(_ transaction: ClientTransactionID, refused: Bool) {
        guard let index = closedLooks.reopening.firstIndex(where: { $0.transaction == transaction }) else { return }
        let look = closedLooks.reopening.remove(at: index).look
        if refused, !closedLooks.kept.contains(where: { $0.tab == look.tab }) { closedLooks.kept.append(look) }
    }

    /// The reopen of `transaction` was answered and named `tab`, and the store applied what came before the reply
    /// (`sequence`): the daemon's tab has the stand-in's place from here on (``ProvisionalTab/created(_:surface:in:)``),
    /// paired by its `tab-added` already or by the reply's id now. Returns that tab's surface; nil when the records
    /// hold no such tab (the stand-in goes) or the person closed the stand-in first (the daemon's tab closes).
    public func reopenLanded(_ transaction: ClientTransactionID, tab: ResourceID?, through sequence: UInt64?) -> SurfaceID? {
        let look = closedLooks.reopening.first { $0.transaction == transaction }?.look
        reopenAnswered(transaction, refused: false)
        let paired = intentLog.entries.first { $0.transaction == transaction && $0.createdConfirmed }?.createdSurface
        guard let surface = paired ?? tab.flatMap({ self.tab(idOrResource: $0.rawValue) })?.surface else {
            rejectIntent(transaction)
            return nil
        }
        if paired == nil, let look { carry(look, to: surface) }
        let cancelled = creations.wasCancelled(transaction)
        ProvisionalTab.created(transaction, surface: surface, in: self)
        if let sequence { noteSettled(transaction, at: sequence) } else { noteSettledAtNextSnapshot(transaction) }
        return cancelled ? nil : surface
    }
}
