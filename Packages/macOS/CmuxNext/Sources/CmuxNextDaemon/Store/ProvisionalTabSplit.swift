import Foundation

/// The overlay of a tab moved into a new split under a client-minted pane id (`Intent.splitTab`,
/// `move-tab-to-split {pane_id}`, `tab-split-client-pane-v1`): in the drop's turn the provisional pane shows beside
/// the target as a split does (``ProvisionalSplit``), the tab moves into it as a dock's does (``ProvisionalDock``),
/// and a source pane the move empties leaves the visible records with its split, as the daemon closes it
/// (cmux-tui `commit_tab_drag_keyed`). Before, the drop showed nothing until the reply and the snapshot the move's
/// echo asks for: the echo names a pane the store has never heard of.
///
/// Undone exactly, in reverse; never applied once the daemon's layout places the pane with the same public id.
/// Between that pane and its layout the split places the daemon's pane. It applies only where it can show the
/// daemon's result (``mirrors(source:target:empties:sizing:in:)``); elsewhere the tab waits for the daemon.
@MainActor enum ProvisionalTabSplit {
    /// What one apply changed, so its undo restores exactly that.
    struct Undo: Equatable {
        /// The split's own inverse (``ProvisionalSplit/undo(screen:layout:columns:pane:in:)``): the target's screen,
        /// its trees before the split, and the provisional pane inserted (nil when the split placed the daemon's pane).
        let screen: ScreenID
        let layout: LayoutNode
        let columns: [ColumnSnapshot]
        let pane: PaneID?
        let surface: SurfaceID
        /// Where the tab was; nil when the records already had it in the new pane.
        var moved: Moved?
        /// The source pane the move emptied, taken out of the visible records.
        var hidden: HiddenPane?
    }

    /// The pane the tab left and its index there, and the pane it moved into.
    struct Moved: Equatable {
        let source: PaneID
        let index: Int
        let holder: PaneID
    }

    static func apply(surface: SurfaceID, target: PaneID, direction: SplitDirection, ratio: Double,
                      provisional: ProvisionalPane, to store: DaemonStore) -> IntentUndo? {
        guard !ProvisionalSplit.daemonPlaces(provisional, in: store), let source = store.pane(containing: surface),
              let index = source.tabs.firstIndex(where: { $0.surface == surface }),
              let shown = ProvisionalSplit.shownPane(target, in: store) else { return nil }
        let daemon = ProvisionalSplit.daemonPane(provisional, in: store)
        let lands = source !== daemon
        let empties = lands && source.tabs.count == 1
        guard mirrors(source: source, target: shown, empties: empties, sizing: provisional.sizing, in: store) else { return nil }
        // The split shows the pane with no tab of its own: the moved tab is its one tab.
        let seeded = daemon == nil && !store.provisionalPanes.keys.contains(provisional.paneID)
        if seeded {
            store.provisionalPanes[provisional.paneID] = PaneModel(PaneSnapshot(
                id: provisional.handle, resourceID: ResourceID(rawValue: provisional.paneID), tabs: []))
        }
        guard case .splitPane(let screen, let layout, let columns, let pane)? = ProvisionalSplit.apply(
            target: target, direction: direction, ratio: ratio, provisional: provisional, to: store) else {
            if seeded { store.provisionalPanes[provisional.paneID] = nil }
            return nil
        }
        var undo = Undo(screen: screen, layout: layout, columns: columns, pane: pane, surface: surface)
        guard let holder = daemon ?? store.pane(provisional.handle) else {
            Self.undo(undo, in: store)
            return nil
        }
        if lands, let tab = source.removeTab(surface: surface) {
            holder.insertTab(tab, at: 0)
            store.index.insert(tab, in: holder)
            store.index.noteTabOrderChanged()
            undo.moved = Moved(source: source.handle, index: index, holder: holder.handle)
        }
        guard empties, source.tabs.isEmpty else { return .splitTab(undo) }
        guard let hidden = CancelledCreation.hidePane(source, in: store) else {
            Self.undo(undo, in: store)
            return nil
        }
        undo.hidden = hidden
        if provisional.sizing == .even {
            equalizeAfterCollapse(hidden, leaf: holder.handle, direction: direction, target: screen, in: store)
        }
        return .splitTab(undo)
    }

    static func undo(_ undo: Undo, in store: DaemonStore) {
        // Applied: the split, the move, the hide. Undone in reverse.
        if let hidden = undo.hidden { CancelledCreation.unhide(.hiddenPane(hidden), in: store) }
        if let moved = undo.moved {
            if let source = store.panesByHandle[moved.source], let tab = store.panesByHandle[moved.holder]?.removeTab(surface: undo.surface) {
                source.insertTab(tab, at: moved.index)
                store.index.insert(tab, in: source)
                store.index.noteTabOrderChanged()
            } else {
                store.reportMirrorViolation("intent overlay undo found split surface \(undo.surface) missing from pane \(moved.holder)")
            }
        }
        ProvisionalSplit.undo(screen: undo.screen, layout: undo.layout, columns: undo.columns, pane: undo.pane, in: store)
    }

    /// Whether the store can show what the daemon's commit makes of a move from `source` into a new split beside
    /// `target`: both screens are unzoomed trees of plain splits (no stack, no floating pane, no node this client does
    /// not know), and a source pane the move empties (`empties`) is another pane than the target, has a sibling in its
    /// tree and is not a whole column or row. A zoomed screen is unzoomed by the daemon, a stack and a floating pane
    /// have rules of their own, a tree's only pane closes its screen, and a column or row that closes moves the ones
    /// beside it: none of those is shown here, so such a move waits for the daemon. With `sizing` `.even` an emptied
    /// source also needs screens without rows (the daemon's close sizing stops at row splits, which a row's tree here
    /// does not name).
    static func mirrors(source: PaneModel, target: PaneID, empties: Bool, sizing: SplitSizingPolicy?, in store: DaemonStore) -> Bool {
        guard let targetScreen = store.screen(containing: target), let sourceScreen = store.screen(containing: source.handle),
              isPlain(targetScreen), isPlain(sourceScreen), targetScreen.layout.paneIDs.contains(target) else { return false }
        guard empties else { return true }
        let handle = source.handle, panes = sourceScreen.layout.paneIDs
        guard handle != target, panes.contains(handle), panes.count > 1 else { return false }
        for column in sourceScreen.columns where column.layout.paneIDs.contains(handle) {
            if column.layout == .leaf(handle) || column.rows.contains(where: { $0.layout == .leaf(handle) }) { return false }
        }
        guard sizing == .even else { return true }
        return [targetScreen, sourceScreen].allSatisfy { screen in screen.columns.allSatisfy(\.rows.isEmpty) }
    }

    /// An unzoomed screen whose trees hold only splits and leaves, with no floating pane.
    private static func isPlain(_ screen: ScreenModel) -> Bool {
        guard screen.zoomedPane == nil, screen.floating.isEmpty, isPlain(screen.layout) else { return false }
        return screen.columns.allSatisfy { column in isPlain(column.layout) && column.rows.allSatisfy { isPlain($0.layout) } }
    }

    private static func isPlain(_ node: LayoutNode) -> Bool {
        switch node {
        case .leaf: true
        case .split(_, _, _, _, let a, let b): isPlain(a) && isPlain(b)
        case .stack, .unknown: false
        }
    }

    /// The even sizing of a move that emptied its source pane (cmux-tui `re_equalize_after_tab_drag_collapse`): the
    /// chain the closed pane left is equalized on its screen, in the tree that held it, then the new pane's chain on
    /// the target's screen. A screen with columns keeps its sizes in its columns' trees, as ``ProvisionalSplit`` does.
    private static func equalizeAfterCollapse(_ hidden: HiddenPane, leaf: PaneID, direction: SplitDirection, target: ScreenID,
                                              in store: DaemonStore) {
        let closed = hidden.pane.handle
        if let screen = store.screensByHandle[hidden.screen] {
            let before = hidden.columns.first { $0.layout.paneIDs.contains(closed) }?.layout ?? hidden.layout
            if let chain = ProvisionalSplitEqualizer.closedChain(of: closed, in: before) {
                resize(screen) { ProvisionalSplitEqualizer.equalizeChain(in: $0, around: chain.surviving, axis: chain.axis) }
            }
        }
        if let screen = store.screensByHandle[target] {
            resize(screen) { ProvisionalSplitEqualizer.equalizeChain(in: $0, containing: leaf, direction: direction) }
        }
    }

    /// Runs `sized` on the trees that hold `screen`'s sizes: each column's tree, or the screen's tree without columns.
    private static func resize(_ screen: ScreenModel, _ sized: (LayoutNode) -> LayoutNode) {
        guard !screen.columns.isEmpty else {
            let layout = sized(screen.layout)
            if layout != screen.layout { screen.layout = layout }
            return
        }
        let columns = screen.columns.map { column -> ColumnSnapshot in
            var column = column
            column.layout = sized(column.layout)
            return column
        }
        if columns != screen.columns { screen.columns = columns }
    }
}
