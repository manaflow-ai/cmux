public import CmuxNextDaemon

/// A non-end slot for a newly opened tab (the end is nil: the daemon appends).
@MainActor public enum NewTabSlotTarget: Equatable {
    /// Right after this tab, after its tab group; `joins`: in its group (a duplicate, as Chrome's).
    case after(TabModel, joins: Bool = false)
    /// First after the pinned tabs of the pane this tab is in.
    case start(TabModel)

    public var joins: TabModel? { if case .after(let tab, true) = self { tab } else { nil } }
    public var anchor: TabModel { switch self { case .after(let tab, _), .start(let tab): tab } }

    public static func == (lhs: NewTabSlotTarget, rhs: NewTabSlotTarget) -> Bool {
        switch (lhs, rhs) {
        case (.after(let a, let x), .after(let b, let y)): return a === b && x == y
        case (.start(let a), .start(let b)): return a === b
        default: return false
        }
    }
}

/// Resolves a client-side tab anchor (`TabModel`) into a `tab-create-place-v1`
/// ``TabPlace`` value that both the optimistic ``DaemonStore`` overlay and
/// cmux-tui `tab_place` understand identically.
@MainActor public struct TabCreatePlaceResolver {
    public init() {}
    /// Resolves `target` into `(place, legacy)` for `pane` on `daemon`.
    /// When `daemon` serves `tab-create-place-v1`, returns `(place, nil)` so no post-create
    /// `TabMoves.move` runs; older daemons (or an unplaceable interior stand-in) fall back
    /// to `(nil, target)`.
    public static func resolve(_ target: NewTabSlotTarget?, in pane: PaneModel,
                               daemon: DaemonService) -> (place: TabPlace?, legacy: NewTabSlotTarget?) {
        guard let target else { return (nil, nil) }
        guard daemon.supports(DaemonCapability.tabCreatePlace.rawValue) else { return (nil, target) }
        switch target {
        case .start: return (.start, nil)
        case .after(let anchor, let joins):
            if let place = after(anchor, joins: joins, in: pane, store: daemon.store) { return (place, nil) }
            return pane.tabs.last === anchor ? (nil, nil) : (nil, target)
        }
    }

    /// Right after `anchor` (after its tab group unless `joins` is true).
    ///
    /// - Daemon tab: `.after(anchor.surface, joins:)`.
    /// - Replaced stand-in: `.after(replacement.surface, joins:)`.
    /// - Underway `.createTab` stand-in: `.afterCreation(transaction, joins:)`,
    ///   so rapid `Cmd+T` / `Ctrl-\`` bursts chain cleanly in arrival order.
    /// - Workspace-first or split-first stand-in (not registered in `tab_place`):
    ///   `nil` (the pane holds only that tab, so appending lands right after it).
    public static func after(_ anchor: TabModel, joins: Bool = false, in pane: PaneModel, store: DaemonStore) -> TabPlace? {
        let joinsGroup = joins && anchor.tabGroup != nil
        if !ProvisionalTab.isProvisional(surface: anchor.surface) {
            return .after(anchor.surface, joins: joinsGroup)
        }
        if let replacement = store.creations.replacement(ofStandIn: anchor.id, in: pane) {
            return .after(replacement.surface, joins: joinsGroup)
        }
        if let transaction = store.creations.creationTransaction(ofStandIn: anchor.id) {
            return .afterCreation(transaction, joins: joinsGroup)
        }
        return nil
    }

    /// Right before `anchor` (before its tab group unless `joins` is true).
    public static func before(_ anchor: TabModel, joins: Bool = false, in pane: PaneModel, store: DaemonStore) -> TabPlace? {
        let joinsGroup = joins && anchor.tabGroup != nil
        if !ProvisionalTab.isProvisional(surface: anchor.surface) {
            return .before(anchor.surface, joins: joinsGroup)
        }
        if let replacement = store.creations.replacement(ofStandIn: anchor.id, in: pane) {
            return .before(replacement.surface, joins: joinsGroup)
        }
        return nil
    }

    /// First slot after any pinned tabs of the pane.
    public static var start: TabPlace { .start }

    /// The slot right beside New Tab page `page` when replacing it in place
    /// (joining `page`'s tab group if it belongs to one).
    public static func replacing(_ page: TabModel, in pane: PaneModel, store: DaemonStore) -> TabPlace? {
        after(page, joins: page.tabGroup != nil, in: pane, store: store)
    }
}
