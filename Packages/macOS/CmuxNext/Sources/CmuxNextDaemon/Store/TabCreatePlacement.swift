import Foundation

/// Computes the exact strip insertion slot and tab group for an optimistic
/// `.createTab` intent on a `PaneModel`, matching cmux-tui `tab_place.rs::settle`
/// and `place_list.rs` hole resolution so the stand-in tab spawns in its final
/// position with zero post-create rearrangement.
@MainActor enum TabCreatePlacement {
    struct Landing: Equatable {
        let index: Int
        let group: TabGroupID?
    }

    private enum Wanted {
        case after(Int)
        case before(Int)
        case start
        case end
    }

    /// Resolves `place` against `pane.tabs` and `store.intentLog`.
    static func land(_ place: TabPlace?, in pane: PaneModel, store: DaemonStore) -> Landing {
        guard let place else { return Landing(index: pane.tabs.count, group: nil) }
        var visited: Set<ClientTransactionID> = []
        let resolved = resolveWanted(place, in: pane, store: store, visited: &visited)
        return settle(in: pane.tabs, wanted: resolved.wanted, joins: resolved.joins)
    }

    private static func resolveWanted(_ place: TabPlace, in pane: PaneModel, store: DaemonStore,
                                      visited: inout Set<ClientTransactionID>) -> (wanted: Wanted, joins: Bool) {
        let joins = place.joins == true
        if place.start == true { return (.start, false) }
        if let after = place.after {
            if let index = pane.tabs.firstIndex(where: { $0.surface == after }) { return (.after(index), joins) }
            return (.end, false)
        }
        if let before = place.before {
            if let index = pane.tabs.firstIndex(where: { $0.surface == before }) { return (.before(index), joins) }
            return (.end, false)
        }
        if let transaction = place.afterCreation {
            return resolveAfterCreation(transaction, joins: joins, in: pane, store: store, visited: &visited)
        }
        return (.end, false)
    }

    /// Resolves `after_creation` against (1) the creation's live daemon tab,
    /// (2) its currently shown stand-in tab, or (3) its own place if the
    /// creation was cancelled/closed before this one landed (matching Rust
    /// `PlaceLists` hole semantics).
    private static func resolveAfterCreation(_ transaction: ClientTransactionID, joins: Bool,
                                             in pane: PaneModel, store: DaemonStore,
                                             visited: inout Set<ClientTransactionID>) -> (wanted: Wanted, joins: Bool) {
        if let surface = store.intentLog.surface(forCreation: transaction),
           let index = pane.tabs.firstIndex(where: { $0.surface == surface }) {
            return (.after(index), joins)
        }
        if let entry = store.intentLog.entries.first(where: { $0.transaction == transaction }) {
            if !entry.closeWhenCreated, !entry.standInClosed,
               let standIn = entry.kind.standInTab,
               let index = pane.tabs.firstIndex(where: { $0.surface == standIn.surface }) {
                return (.after(index), joins)
            }
            if visited.insert(transaction).inserted,
               case .createTab(_, _, let parentPlace) = entry.kind, let parentPlace {
                return resolveWanted(parentPlace, in: pane, store: store, visited: &visited)
            }
        }
        return (.end, false)
    }

    /// Exact Swift mirror of cmux-tui `tab_place.rs::settle`:
    /// - Never places a tab before any pinned tab (`floor`).
    /// - When `joins` is true and the anchor is in a tab group, joins that group at `index`.
    /// - When `joins` is false, never splits a tab group run: moves past the run for `.after`,
    ///   or to the start of the run (clamped to `floor`) for `.before`.
    private static func settle(in tabs: [TabModel], wanted: Wanted, joins: Bool) -> Landing {
        let floor = tabs.lastIndex(where: \.pinned).map { $0 + 1 } ?? 0
        let raw: Int
        let anchorIndex: Int?
        let before: Bool
        switch wanted {
        case .after(let anchor): (raw, anchorIndex, before) = (anchor + 1, anchor, false)
        case .before(let anchor): (raw, anchorIndex, before) = (anchor, anchor, true)
        case .start: (raw, anchorIndex, before) = (0, nil, false)
        case .end: return Landing(index: tabs.count, group: nil)
        }
        let index = min(max(raw, floor), tabs.count)
        let anchorGroup = anchorIndex.flatMap { tabs[checked: $0]?.tabGroup }
        if joins, let group = anchorGroup {
            return Landing(index: index, group: group)
        }
        let left = tabs.prefix(index)
        let right = tabs.dropFirst(index)
        let around = left.compactMap(\.tabGroup).first { group in right.contains { $0.tabGroup == group } }
        guard let around else { return Landing(index: index, group: nil) }
        if before {
            let start = tabs.firstIndex { $0.tabGroup == around } ?? index
            return Landing(index: max(start, floor), group: nil)
        }
        let end = tabs.lastIndex { $0.tabGroup == around }.map { $0 + 1 } ?? index
        return Landing(index: end, group: nil)
    }
}
