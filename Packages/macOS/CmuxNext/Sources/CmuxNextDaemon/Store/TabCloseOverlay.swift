import Foundation

/// The overlay of a ``Intent/closeTabs(surfaces:)`` intent: the daemon tabs the person closed
/// are out of the visible records from the input's turn until the daemon's records drop them
/// (tab-spam-race). Before this, a close hid its tabs in the app only, until the command's
/// reply; a reply that came before its `tab-closed` event was applied showed the closed tab
/// again, and Cmd-T / Cmd-W spam flickered tabs back in.
@MainActor struct TabCloseOverlay {
    let store: DaemonStore

    /// Takes every listed daemon tab the records hold out of its pane; nil when none is there.
    /// A provisional tab is never listed (its close cancels its creation, ``CancelledCreation``).
    func apply(_ surfaces: [SurfaceID]) -> IntentUndo? {
        var hidden: [HiddenTab] = []
        for surface in surfaces where !ProvisionalTab.isProvisional(surface: surface) {
            guard let tab = store.tab(surface: surface), let pane = store.index.pane(holding: tab),
                  let index = pane.tabs.firstIndex(where: { $0 === tab }), let removed = pane.removeTab(surface: surface) else { continue }
            store.index.remove(removed)
            store.keepLook(of: removed, closedIn: pane) // what Reopen Closed Tab shows in its key's turn (`ClosedTabLook`)
            hidden.append(HiddenTab(tab: removed, pane: pane.handle, index: index))
        }
        guard !hidden.isEmpty else { return nil }
        store.intentLog.noteClosed(hidden.map { ($0.tab.id, $0.tab.surface) })
        store.index.noteTabOrderChanged()
        return .closedTabs(hidden)
    }

    /// Puts the tabs back at their places, last removed first.
    func undo(_ hidden: [HiddenTab]) {
        for entry in hidden.reversed() { CancelledCreation.unhide(.hiddenTab(entry), in: store) }
    }

    /// A hidden tab (a close's, a cancelled creation's, a guessed or stand-in's) that a lift put back into a pane the apply then closed (`pane-closed` before the tab's `tab-closed`,
    /// which then names no pane) stays in that pane's record, which no store list holds any more, so the overlay's restore
    /// cannot hide it again. The pane's controller still observes that record while its pane leaves, and showed the closed
    /// tab again until the landing (CLOSE VARIANTS 3, P0 late start Cost 2). It leaves that record now. A tab still listed
    /// (the restore hid it, or the daemon kept it) is not touched. `orphaned` holds only panes the confirmed records no
    /// longer list (read before the restore): a pane that a pending intent hides again (a stand-in pane close) keeps its tab.
    func dropFromClosedPanes(_ orphaned: [(tab: TabModel, pane: PaneModel)]) {
        for (tab, pane) in orphaned where store.index.pane(holding: tab) == nil && store.pane(pane.handle) !== pane {
            if pane.tabs.contains(where: { $0 === tab }) { pane.removeTab(tab) } // its own record, not another of the surface
        }
    }

    /// Whether the confirmed records (the overlay is lifted) still hold a closed tab: the intent
    /// stays, so its settlement and the daemon's `tab-closed` land in one apply.
    func daemonHolds(_ surfaces: [SurfaceID]) -> Bool {
        surfaces.contains { store.tab(surface: $0) != nil }
    }
}

extension DaemonStore {
    /// Closes daemon tabs `surfaces` in the visible state now: a close intent hides them until
    /// the daemon's records drop them. The caller sends the close and then calls
    /// ``noteSettled(_:at:)`` with the event sequence read after the reply,
    /// ``noteSettledAtNextSnapshot(_:)`` when the outcome is unknown, or ``rejectIntent(_:)``
    /// when it failed (the tabs show again: the daemon kept them).
    ///
    /// - Parameter surfaces: The daemon tabs to close; provisional surfaces are ignored.
    /// - Returns: The close's transaction, or nil when none of them is shown.
    public func intendClose(_ surfaces: [SurfaceID]) -> ClientTransactionID? {
        let shown = surfaces.filter { !ProvisionalTab.isProvisional(surface: $0) && tab(surface: $0) != nil }
        guard !shown.isEmpty else { return nil }
        let transaction = ClientTransactionID.generate()
        intend(.closeTabs(surfaces: shown), transaction: transaction)
        return transaction
    }
}

extension DaemonStore {
    /// Whether the person closed the daemon tab with this id or surface lately and the close settled, so a wait for it
    /// to be listed can stop: it never comes back (Leo 2026-11-05: "delete the proper thing"). Cmd-T twice, then the
    /// first tab closed before its reply: the second's move waited out the first's list wait (`NewTabSlot.listLimit`,
    /// 10 s), past its open, and the second tab fell to the end of the strip. A close still pending (held for a running
    /// program's confirmation, or not answered) can still give the tab back, so it does not count. Observes the tab
    /// lists (`tabListRevision`), which change as a close settles.
    public func closedLately(_ tab: String) -> Bool { intentLog.closedTabs.last { $0.id == tab }.map { closeSettled($0.surface) } ?? false }
    public func closedLately(_ surface: SurfaceID) -> Bool { intentLog.closedTabs.contains { $0.surface == surface } && closeSettled(surface) }

    /// Whether a close of the daemon tab with this id or surface is in the log (held back from the daemon, or not
    /// answered): the tab is hidden and can still come back. False after the close settled, and after the daemon
    /// refused it. Observes the tab lists (`tabListRevision`), which change as a close leaves the log.
    public func closePending(_ tab: String) -> Bool { intentLog.closedTabs.last { $0.id == tab }.map { !closeSettled($0.surface) } ?? false }
    public func closePending(_ surface: SurfaceID) -> Bool { !closeSettled(surface) }

    private func closeSettled(_ surface: SurfaceID) -> Bool {
        _ = tabListRevision
        return !intentLog.entries.contains { if case .closeTabs(let surfaces) = $0.kind { surfaces.contains(surface) } else { false } }
    }

    /// The ids of the daemon tabs whose close is in flight (hidden by a pending close intent).
    public var closingTabIDs: Set<String> {
        intentLog.entries.reduce(into: Set<String>()) { ids, entry in
            if case .closedTabs(let hidden)? = entry.undo { ids.formUnion(hidden.map(\.tab.id)) }
        }
    }

    /// `move-tab`'s final index and the tab's current index in the daemon's order of `pane` for a move of `surface`
    /// to `index` of the visible `pane.tabs`. A close held back from the daemon (``holdTabs(_:)``, `HiddenTabClose`
    /// while its read decides) leaves its tabs out of the visible order but not the daemon's, and its close goes out
    /// after this move: the tab goes right before the visible tab now at `index` (else last), so it no longer lands one
    /// slot early (Leo 2026-11-05, the close/create shuffle: Cmd-T after b, close a, the new tab ended first). A close
    /// already sent reaches the daemon before the move, so its tabs do not count.
    public func daemonMoveIndex(_ index: Int, moving surface: SurfaceID, in pane: PaneModel) -> (final: Int, current: Int?) {
        let others = pane.tabs.map(\.surface).filter { $0 != surface }, order = daemonOrder(of: pane)
        let full = order.filter { $0 != surface }
        let final = others.dropFirst(index).first.flatMap { full.firstIndex(of: $0) } ?? full.count
        return (final, order.firstIndex(of: surface))
    }

    /// The daemon's order of `pane`'s tabs: the visible tabs, and the tabs of each close held back from the daemon.
    func daemonOrder(of pane: PaneModel) -> [SurfaceID] {
        var order = pane.tabs.map(\.surface)
        // Each held close's overlay undone, newest first, as `TabCloseOverlay.undo` would.
        for entry in intentLog.entries.reversed() {
            guard case .closedTabs(let hidden)? = entry.undo else { continue }
            for tab in hidden.reversed() where tab.pane == pane.handle && heldTabIDs.contains(tab.tab.id) { order.insert(tab.tab.surface, at: min(tab.index, order.count)) }
        }
        return order
    }
}
