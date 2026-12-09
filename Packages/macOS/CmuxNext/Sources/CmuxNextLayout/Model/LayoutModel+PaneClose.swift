/// A pane close shown in the key's turn (plans/cmux-next/close-animation/DESIGN.md): the pane
/// leaves the shown screens, and with `layout.splitSizing` even its chain takes the sizes the close
/// leaves (`pane_close_split_changes`), in one layout. A column's only pane takes its column with it, and with
/// `layout.newColumnWidth` fitScreen the columns left share the viewport again. Nothing is sent: the
/// caller sends the close, and the daemon's tree without the pane then shows what is already shown.
///
/// A close's sizes (split ratios under `layout.splitSizing` even, column widths under
/// `layout.newColumnWidth` fitScreen) are derived, never held per split or column: the shown sizes
/// are the daemon's, then the sizes of closes that landed while others were pending
/// (`landedCloseSizes`), then each pending close in the order it was shown,
/// its sizing taken against the layout before it. So overlapping closes, in one split chain or
/// across columns, their echoes in any order and a refusal of any of them each show what the
/// closes still pending leave, and the sizes go to the daemon once, when the screen's last pending
/// close resolves (`flushLandedCloseSizes`).
extension LayoutModel {
    /// Hides `pane` from the shown screens with its chain's close sizing, in this turn.
    ///
    /// A pane with a sibling in its split tree closes this way, and so does a column's only pane
    /// when another column stays (Leo 2026-10-25: "we should never block stuff on the tab
    /// animation"; the column used to wait for the daemon's tree while its emptied strip played the
    /// tab's close), and so does a pane in a column with rows (its row's tree loses it; a row it
    /// empties leaves the column). The screen's last pane leaves with
    /// the daemon's tree.
    ///
    /// - Parameters:
    ///   - pane: The pane whose last tab (or which) closes.
    ///   - sizedByDaemon: The command that removes the pane carries `close_sizing`, so an atomic-close
    ///     daemon equalizes its chain in the same commit. False for a pane a tab move empties
    ///     (`move-tab`, `move-tab-to-workspace`): the daemon drops it without sizing, and the client
    ///     sends the even sizes when it lands (#77094).
    /// - Returns: The pending close, for ``settlePaneClose(_:)`` or ``cancelPaneClose(_:)``; nil when
    ///   the pane is not shown or nothing stays to take its space (e.g. the screen's lone pane).
    ///   A zoomed tiled pane with siblings optimistically unzooms and closes.
    public func showPaneClose(_ pane: PaneID, sizedByDaemon: Bool = true) -> PendingPaneClose? {
        if let existing = paneCloses[pane], existing.handedOff {
            let close = LayoutSizingBatch.handOffClose(pane, existing: existing, in: self)
            paneCloses[pane]?.sizedByDaemon = sizedByDaemon
            return close
        }
        struct Request: Encodable { var pane: PaneID, layout: ScreenLayout, sizing: PaneCloseReply.Sizing }
        guard let target = closableScreen(pane),
              let shown = PaneCloseReply.call("pane_close_show", Request(pane: pane, layout: target.baseLayout, sizing: closeSizing))?.shown
        else { return nil }
        let close = PendingPaneClose(pane: pane, successor: shown.successor, transaction: .make())
        paneCloseSequence += 1
        let affectedSplits = Set(shown.splits), affectedColumns = Set(shown.columns)
        paneCloses[pane] = PaneCloseHold(transaction: close.transaction, sequence: paneCloseSequence, sizedByDaemon: sizedByDaemon,
                                         splits: affectedSplits, columns: affectedColumns)
        // The sizes this close leaves supersede sent sizes the daemon has not acknowledged yet for the
        // same splits and columns (an earlier close's flush): those apply after the closes in `overlaid`
        // and would hold the chain at the older sizes until their reply. Rust names them under the sizing.
        supersedeSentRatios(affectedSplits.union(LayoutSizingBatch.pendingSplitSizingSplits(containing: pane, in: self)))
        supersedeSentWidths(affectedColumns)
        showOverlaid()
        if focusedPane == pane, let successor = close.successor { focus(successor, notify: false) }
        return close
    }

    /// Whether ``showPaneClose(_:)`` would show `pane`'s close now (it changes nothing): a close
    /// that may still be rolled back (a terminal's close while the daemon's read decides) hides the
    /// pane only when the layout can show it leaving.
    public func canShowPaneClose(_ pane: PaneID) -> Bool {
        closableScreen(pane).flatMap { Self.removingSplitPane(pane, from: $0.baseLayout) } != nil
    }

    private func closableScreen(_ pane: PaneID) -> (screen: LayoutScreen, baseLayout: ScreenLayout)? {
        LayoutZoomedClose.closable(pane, in: screens, paneCloses: paneCloses)
    }

    /// The sizing settings a close reads.
    var closeSizing: PaneCloseReply.Sizing { .init(even: splitSizing == .even, fits: newColumnWidthMode == .fitScreen) }

    /// The daemon accepted the close: the next snapshot says what is true (it was asked after the
    /// close committed), with the pane or without it.
    public func settlePaneClose(_ close: PendingPaneClose) {
        guard paneCloses[close.pane]?.transaction == close.transaction else { return }
        paneCloses[close.pane]?.settled = true
    }

    /// The daemon refused the close: the pane and its chain's sizes come back at once; the closes
    /// still pending keep theirs, and when none is left the sizes of those that landed go out.
    public func cancelPaneClose(_ close: PendingPaneClose) {
        guard paneCloses[close.pane]?.transaction == close.transaction else { return }
        paneCloses[close.pane] = nil
        showOverlaid()
        flushLandedCloseSizes()
    }

    /// Marks `pane`'s pending close for immediate adoption by the next ``showPaneClose(_:)`` call without
    /// restoring the pane or triggering a second layout commit (used when `TabCloseGuard` proceeds with close).
    public func handOffPaneClose(_ pane: PaneID) {
        paneCloses[pane]?.handedOff = true
    }

    /// Withdraws `pane`'s pending close only if ``handOffPaneClose(_:)`` was called and nothing adopted it.
    @discardableResult
    public func withdrawUnadoptedPaneClose(_ pane: PaneID) -> Bool {
        guard paneCloses[pane]?.handedOff == true else { return false }
        return withdrawPaneClose(pane)
    }

    /// Takes back `pane`'s pending close, whoever showed it, as a refusal does: the caller shows the pane
    /// again (a rolled-back hide) or hands the close on to one shown in this same turn.
    /// - Returns: Whether a close was pending.
    @discardableResult
    public func withdrawPaneClose(_ pane: PaneID) -> Bool {
        guard let hold = paneCloses[pane] else { return false }
        cancelPaneClose(PendingPaneClose(pane: pane, successor: nil, transaction: hold.transaction))
        return true
    }

    /// Whether `pane` is hidden by a pending close.
    public func isClosing(_ pane: PaneID) -> Bool { paneCloses[pane] != nil }

    /// The holds a daemon snapshot ends: the pane left its tree (the close landed; its sizes are
    /// the landed close sizes, `noteLandedCloses`), or the close was settled and this snapshot is
    /// the truth (pre-settlement intermediate snapshots keep the hold alive).
    func resolvePaneCloses(in screens: [LayoutScreen]) {
        for (pane, hold) in paneCloses where hold.settled || !screens.contains(where: { LayoutZoomedClose.screenContains(pane, in: $0) }) {
            paneCloses[pane] = nil
        }
    }

    /// The pending closes, in the order they were shown.
    var orderedPaneCloses: [PaneID] {
        paneCloses.sorted { $0.value.sequence < $1.value.sequence }.map(\.key)
    }

    /// `layout` with the landed close sizes, then each pending close in order: its pane out and the
    /// sizes it leaves, its chain's even ratios and, under fit-screen, its columns' widths
    /// (``LayoutModel`` above). No call while nothing is pending or landed.
    func overlayingPaneCloses(_ layout: ScreenLayout) -> ScreenLayout {
        struct Request: Encodable { var layout: ScreenLayout, closes: [PaneID], landed: LandedCloseSizes, sizing: PaneCloseReply.Sizing }
        let closes = orderedPaneCloses.filter(layout.contains)
        guard !closes.isEmpty || !landedCloseSizes.isEmpty else { return layout }
        let request = Request(layout: layout, closes: closes, landed: landedCloseSizes, sizing: closeSizing)
        return PaneCloseReply.call("pane_close_overlay", request)?.layout ?? layout
    }

    /// Shown closes that landed on screens that did not simultaneously gain panes (coalesced close+reopen).
    func noteLandedCloses(from old: [LayoutScreen], to new: [LayoutScreen], landed: Set<PaneID>) {
        struct Request: Encodable {
            var old, new: [PaneCloseReply.Screen], closes: [PaneID], landedPanes: [PaneID], landed: LandedCloseSizes
            var sizing: PaneCloseReply.Sizing
        }
        let old = old.map(LayoutZoomedClose.sizingScreen).filter { screen in
            landed.contains(where: screen.layout.contains)
                && new.first { $0.id == screen.id }.map { Set($0.layout.panes).isSubset(of: screen.layout.panes) } ?? false
        }
        guard !old.isEmpty else { return }
        let new = new.filter { screen in old.contains { $0.id == screen.id } }
        let request = Request(old: old.map(PaneCloseReply.Screen.init), new: new.map(PaneCloseReply.Screen.init), closes: orderedPaneCloses,
                              landedPanes: Array(landed), landed: landedCloseSizes, sizing: closeSizing)
        if let sizes = PaneCloseReply.call("pane_close_note_landed", request)?.landed { landedCloseSizes = sizes }
    }

    /// True while synchronously emitting close-equalization intents (re-entrancy safe).
    public var isEmittingCloseSizing: Bool { closeSizingDepth > 0 }
    /// Drops unsent close-equalization sizes before a reopen sends `closed.reopen`.
    public func discardLandedCloseSizes() { landedCloseSizes = LandedCloseSizes() }

    /// Sends landed close sizes of screens with no close pending, once; drops matching or gone splits/columns.
    func flushLandedCloseSizes() {
        struct Request: Encodable { var screens: [ScreenLayout], closing: [PaneID], landed: LandedCloseSizes }
        guard !atomicCloseSizing, !landedCloseSizes.isEmpty else { return }
        let request = Request(screens: daemonScreens.map(\.layout), closing: Array(paneCloses.keys), landed: landedCloseSizes)
        guard let flush = PaneCloseReply.call("pane_close_flush", request) else { return }
        landedCloseSizes = flush.landed ?? LandedCloseSizes()
        closeSizingDepth += 1; defer { closeSizingDepth -= 1 }
        LayoutSizingBatch.send(ratios: flush.ratios ?? [], widths: flush.widths ?? [], transaction: nil, in: self)
    }

    /// Sends even/fit-screen close sizing intents for un-shown pure closes (no panes added on that screen).
    func applyCloseSizing(from old: [LayoutScreen], to new: [LayoutScreen], landed: Set<PaneID> = []) {
        struct Request: Encodable { var old, new: [PaneCloseReply.Screen], landed: [PaneID], sizing: PaneCloseReply.Sizing }
        let sizing = closeSizing, oldScreens = old.map(LayoutZoomedClose.sizingScreen)
        let new = new.filter { screen in
            oldScreens.first { $0.id == screen.id }.map { Set(screen.layout.panes).isStrictSubset(of: Set($0.layout.panes)) } ?? false
        }
        guard sizing.even || sizing.fits, !new.isEmpty else { return }
        let old = oldScreens.filter { screen in new.contains { $0.id == screen.id } }
        let request = Request(old: old.map(PaneCloseReply.Screen.init), new: new.map(PaneCloseReply.Screen.init), landed: Array(landed), sizing: sizing)
        guard let sizes = PaneCloseReply.call("pane_close_sizing", request) else { return }
        closeSizingDepth += 1; defer { closeSizingDepth -= 1 }
        LayoutSizingBatch.send(ratios: sizes.ratios ?? [], widths: sizes.widths ?? [], transaction: nil, in: self)
    }

    /// `layout` without `pane`, or nil when `pane` is the screen's last pane.
    nonisolated static func removingSplitPane(_ pane: PaneID, from layout: ScreenLayout) -> ScreenLayout? {
        struct Request: Encodable { var pane: PaneID, layout: ScreenLayout }
        return PaneCloseReply.call("pane_close_remove", Request(pane: pane, layout: layout))?.layout
    }
}

/// One pane hidden by a pending close (``LayoutModel/showPaneClose(_:)``).
struct PaneCloseHold {
    var transaction: LayoutTransactionID
    /// The order it was shown in: a later close's sizing is taken after an earlier one's.
    var sequence: Int
    /// The daemon accepted the close: the next snapshot wins (pre-settlement snapshots keep the hold).
    var settled = false
    /// Handed off by `TabCloseGuard` to the proceeding `showPaneClose(_:)` call without restoring the pane.
    var handedOff = false
    /// The removing command carries `close_sizing` (an atomic-close daemon sizes the chain itself); false for
    /// a pane a tab move empties, whose landing the client sizes as it does an un-shown close.
    var sizedByDaemon = true
    /// Splits and columns affected by this close, preserved across handoff so superseded overrides still drop.
    var splits: Set<SplitID> = []
    var columns: Set<ColumnID> = []
}
