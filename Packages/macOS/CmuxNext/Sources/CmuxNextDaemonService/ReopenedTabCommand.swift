public import CmuxNextDaemon

/// The store side of Reopen Closed Tab's first frame (tab-close/reopen-in-turn): a stand-in of the closed tab is in
/// its pane's store in the caller's turn, made from the record the store kept when the tab closed
/// (``ClosedTabLook``), so the strip shows the tab with its title and icon in the key's frame, selected, and the pane
/// shows that tab's row; `closed.reopen` runs behind it.
///
/// The daemon reopens a tab under its own id. Its `tab-added` carrying that id takes the stand-in's place in the
/// apply that lists it (``ProvisionalTab/matched(_:in:)``), before or after the reply; the reply's tab id pairs
/// the two when the event did not (``Pending/landed``). A refused reopen takes the stand-in back. A stand-in the
/// person closed first is a cancelled creation: the daemon's tab closes once named.
///
/// A terminal's stand-in has a terminal id of its own, never the closed tab's (a find by that terminal must not
/// name a tab the daemon does not hold): the view the app makes for it waits, empty, and moves to the daemon's tab
/// as a new terminal tab's does (`DaemonCreations.standIn(replacedBy:)`). A browser
/// tab's stand-in has no page of its own: the reopened tab's page restores the closed tab's history
/// (`ClosedBrowserHistories`), which a stand-in's page never does, so the page starts when the daemon's tab is
/// listed, as before. The daemon reopens a browser tab with no title and no icon; the tab keeps the closed tab's
/// until its page reports its own (``DaemonStore/carry(_:to:)``).
///
/// A file page tab's stand-in (a Markdown file, a file in the editor) shows the closed tab's page and route: the
/// app makes its page from the route in the key's turn, as it does for the daemon's tab, so the pane shows the
/// tab's own address row at once, and the daemon's tab takes that page over when it is listed
/// (`DaemonCreations.standIn(replacedBy:)`). Without it the reopened tab arrived a round trip later with a page
/// that had not drawn, and the pane kept the tab before it, address row included, until that page's first frame.
///
/// Stood in for: a terminal tab, an app-rendered browser tab and a file page tab of this Mac's daemon that this
/// app closed and that was not pinned. Not stood in for, shown when the daemon lists them as before: a pinned tab
/// (its slot is among the pinned tabs), any other page tab (Settings, an app's page), an agent chat, a remote
/// terminal, and any tab with no kept record.
public struct ReopenedTabCommand {
    /// The pane the item names, where its tab comes back.
    public let pane: PaneModel
    /// The tab the reopened one goes right after, at its old slot (`TabModel.id`); nil: the pane's first slot.
    public let anchor: String?
    /// The tab group the closed tab was in, while its pane holds that group open; nil otherwise. The daemon lists the
    /// reopened tab with no group and puts it back in a later change: the strip shows the tab in this group from the
    /// stand-in's first frame, after the group's chip (`NewTabSuccession`). A collapsed group hides its tabs: the
    /// tab then shows as the daemon lists it, as before.
    public let group: TabGroupID?
    let look: ClosedTabLook

    /// Nil when nothing stands in for `item` (see the type's comment), or its pane is gone.
    /// - Parameters:
    ///   - item: the closed item being reopened.
    ///   - daemon: the daemon that holds it.
    @MainActor public init?(reopening item: ClosedItem, on daemon: DaemonService) {
        guard let look = daemon.store.closedLook(of: item), Self.standsIn(for: look.snapshot, local: daemon.isLocal),
              let pane = item.paneID.flatMap({ daemon.store.pane(idOrResource: $0.rawValue) }) else { return nil }
        self.pane = pane
        self.anchor = pane.tabs.prefix(max(item.index, 0)).last?.id
        self.group = look.snapshot.tabGroup.flatMap { group in pane.tabGroups.contains { $0.id == group && !$0.collapsed } ? group : nil }
        self.look = look
    }

    /// Whether a stand-in can show closed tab `closed`. `local`: its daemon is this Mac's; a file page's route names
    /// a file for this Mac to read only then (as when the daemon lists the reopened tab).
    static func standsIn(for closed: TabSnapshot, local: Bool) -> Bool {
        guard closed.pinned != true else { return false }
        if closed.kind == .pty { return true }
        if closed.kind == .conversation {
            guard local, let page = closed.conversation?.page else { return false }
            return filePages.contains(page) && closed.conversation?.route?.hasPrefix("/") == true
        }
        return closed.kind == .browser && closed.browserRenderer == "frontend" && closed.url != nil
    }

    /// The page tabs a stand-in shows: the file pages (a Markdown file, a file in the editor), whose route is the
    /// file's path. Any other page tab shows when the daemon lists it.
    static let filePages: Set<String> = ["markdown", "editor"]

    /// The stand-in tab, and what ends it.
    public struct Pending {
        /// The stand-in's tab id (`TabModel.id`), in the pane when ``ReopenedTabCommand/intendNow(on:)`` returns.
        public let tab: String
        /// Its surface.
        public let surface: SurfaceID
        /// The reopen's reply named `tab`: the daemon's tab has the stand-in's place once the store applied what
        /// came before the reply. Returns that tab's surface; nil when the reply names no tab the records hold
        /// (the stand-in goes) or the person closed the stand-in first.
        public let landed: @MainActor (_ tab: ResourceID?) async -> SurfaceID?
        /// The reopen failed or never ran: the stand-in goes, and the closed tab's record is kept again.
        public let failed: @MainActor () -> Void
    }

    /// Shows the stand-in now (the store's intent log), before any await.
    @MainActor public func intendNow(on daemon: DaemonService) -> Pending {
        let provisional = ProvisionalTab(), transaction = ClientTransactionID.generate(), store = daemon.store, look = look
        let closed = look.snapshot
        var standIn: TabSnapshot
        if closed.kind == .pty {
            standIn = provisional.terminal(TerminalID.generate(), cwd: closed.cwd)
        } else if closed.kind == .conversation, let shown = closed.conversation {
            standIn = provisional.conversation(shown) // a file page: the same page and route
        } else {
            standIn = provisional.browser(closed.url ?? "about:blank")
        }
        if !closed.title.isEmpty { standIn.title = closed.title }
        standIn.titleActivity = closed.titleActivity
        standIn.name = closed.name
        standIn.faviconURL = closed.faviconURL
        store.intend(.createTab(pane: pane.handle, provisional: standIn), transaction: transaction)
        store.reopens(look, by: transaction)
        return Pending(tab: provisional.id, surface: provisional.surface, landed: { tab in
            // The records hold the daemon's tab once the store applied what came before the reply.
            let sequence = await daemon.connection?.eventSequence()
            await store.applied(through: sequence)
            return store.reopenLanded(transaction, tab: tab, through: sequence)
        }, failed: {
            store.reopenAnswered(transaction, refused: true)
            store.rejectIntent(transaction)
        })
    }
}
