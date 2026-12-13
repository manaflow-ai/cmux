import Foundation

/// Pinned items (PINNED-ITEMS-END-TO-END, SIDEBAR-TOP-ROWS-AND-PINS):
/// pinned workspaces are full-width rows in `sec_pinned`, a top section
/// under `sec_top` (built-in look, list, no title) that draws each pinned
/// workspace like any workspace row with its pin leading (the pinned section
/// ignores a stored grid or tiles arrangement, see `SectionFlow.mode`). It is not in
/// the defaults: the first pin adds it (`section.add`), so stored layouts
/// do not change, and it draws only while it has items (an untitled empty
/// section has no rows). "Add to Top" puts an item in `sec_top` beside
/// Home and the App Store. Each command is one op against the visible
/// document; pure, so the store's reducer is the only judge.
extension SidebarLayoutDocument {
    public static let pinnedSectionID = LayoutSectionID("sec_pinned")

    /// The pinned section holding `items`.
    public static func pinnedSection(items: [LayoutItem]) -> LayoutSection {
        LayoutSection(id: pinnedSectionID, region: .top, look: .builtIn, arrangement: .list, items: items)
    }

    /// Whether `ref` is a pinned tile.
    public func isPinned(_ ref: LayoutItemRef) -> Bool {
        pinnedItem(ref) != nil
    }

    /// The pinned tile that draws `ref` (in the sidebar document's projection, its document item), or nil. What a window
    /// draws in Pinned is pinned for its menu and its Unpin (Leo 2026-11-29: "you cant unpin right now").
    public func pinnedItem(_ ref: LayoutItemRef) -> LayoutItemID? {
        section(Self.pinnedSectionID)?.items.first { $0.ref == ref }?.id
    }

    /// Whether item `id` is a top row (not a pinned tile): its menu has no Remove from Top, it is dragged out instead.
    /// Leo 2026-11-22 (ask-890db939a2): "why is there even a remove from top option. just move it yourself. you can
    /// drag it anywhere you want."
    public func isTopRow(_ id: LayoutItemID) -> Bool {
        guard let (s, _) = locate(id) else { return false }
        return sections[s].region == .top && sections[s].id != Self.pinnedSectionID
    }

    /// Whether `ref` shows in the top region in any room (a tile or a top
    /// row), so the workspace list leaves it out.
    public func isOnTop(_ ref: LayoutItemRef) -> Bool {
        sections.contains { $0.region == .top && $0.items.contains { $0.ref == ref } }
    }

    /// The values of every `kind` reference the top region shows in `room`.
    public func topValues(kind: String, room: String?) -> Set<String> {
        Set(sections(in: .top, room: room).flatMap(\.items).filter { $0.ref.kind == kind }.map(\.ref.value))
    }

    /// Pins `ref` as the last tile: adds `sec_pinned` (under `sec_top`, else
    /// last in the top region) holding it when the section is missing. Nil
    /// when it is pinned already. `label` (the workspace's name now) is
    /// stored with the tile and drawn while the workspace is closed.
    public func pinOp(_ ref: LayoutItemRef, label: String? = nil, newItem: LayoutItemID = .mint()) -> SidebarLayoutOp? {
        guard !isPinned(ref) else { return nil }
        let item = LayoutItem(id: newItem, ref: ref, label: label)
        if section(Self.pinnedSectionID) != nil { return .itemAdd(item, section: Self.pinnedSectionID, index: Int.max) }
        let top = sections(in: .top, room: nil).map(\.id)
        let index = top.firstIndex(of: Self.topSectionID).map { $0 + 1 } ?? Int.max
        return .sectionAdd(Self.pinnedSection(items: [item]), index: index)
    }

    /// The ops that pin (or unpin) every ref in `refs`, each planned against the document the
    /// earlier ones leave, so they apply in order as one change (Pin on a selection). Refs
    /// already in the asked state add no op.
    public func pinOps(_ refs: [(ref: LayoutItemRef, label: String?)], pinned: Bool) -> [SidebarLayoutOp] {
        guard !refs.isEmpty else { return [] }
        let pins = refs.map { SidebarLayoutReducer.PinRef(ref: $0.ref, label: $0.label, newItem: .mint()) }
        // One Rust planner call (RFD 0226 row 2), where the Swift fold paid one whole-document reduce per ref.
        if let ops = SidebarLayoutReducer.plan(.pinAll(self, pins, pinned: pinned)).ops { return ops }
        var document = self, ops: [SidebarLayoutOp] = []
        for pin in pins {
            guard let op = pinned ? document.pinOp(pin.ref, label: pin.label, newItem: pin.newItem) : document.unpinOp(pin.ref),
                  case let .success(next) = SidebarLayoutReducer.reduce(document, op) else { continue }
            ops.append(op)
            document = next
        }
        return ops
    }

    /// Unpins `ref` (its tile only; a top row of the same ref stays). Nil
    /// when it is not pinned.
    public func unpinOp(_ ref: LayoutItemRef) -> SidebarLayoutOp? {
        section(Self.pinnedSectionID)?.items.first { $0.ref == ref }.map { .itemRemove($0.id) }
    }

    /// Adds `ref` as the last row of `sec_top` ("Add to Top"), else of the
    /// first top items section, else in a new top section. Nil when a top
    /// row already shows it (its tile does not count). `label` is stored like a tile's.
    public func addToTopOp(_ ref: LayoutItemRef, label: String? = nil, newItem: LayoutItemID = .mint(),
                           newSection: LayoutSectionID = .mint()) -> SidebarLayoutOp? {
        guard removeFromTopOp(ref) == nil else { return nil }
        let item = LayoutItem(id: newItem, ref: ref, label: label)
        let target = section(Self.topSectionID).map(\.id)
            ?? sections.first { $0.region == .top && $0.room == nil && $0.content == .items && $0.id != Self.pinnedSectionID }?.id
        if let target { return .itemAdd(item, section: target, index: Int.max) }
        return .sectionAdd(LayoutSection(id: newSection, region: .top, look: .builtIn, items: [item]), index: 0)
    }

    /// Removes `ref` from the top rows ("Remove from Top"; tiles stay).
    /// Nil when no top row shows it.
    public func removeFromTopOp(_ ref: LayoutItemRef) -> SidebarLayoutOp? {
        sections.first { $0.region == .top && $0.id != Self.pinnedSectionID && $0.items.contains { $0.ref == ref } }?
            .items.first { $0.ref == ref }.map { .itemRemove($0.id) }
    }

    /// The op that undoes `op` applied to this document (RECOVERABLE-BY-
    /// DEFAULT, P4): a removed item (by id, or by a ref only one item has)
    /// comes back with its id at its section and index; an added item (alone, or the only item of an added
    /// section) is removed. Nil for other ops, or when `op` changes nothing.
    public func inverse(of op: SidebarLayoutOp) -> SidebarLayoutOp? {
        switch op {
        case let .itemRemove(id):
            guard let (s, i) = locate(id) else { return nil }
            return .itemAdd(sections[s].items[i], section: sections[s].id, index: i)
        case let .itemAdd(item, section, _):
            guard self.section(section)?.items.contains(where: { $0.ref == item.ref }) == false else { return nil }
            return .itemRemove(item.id)
        case let .itemRemoveRef(ref):
            let holders = sections.indices.flatMap { s in sections[s].items.indices.filter { sections[s].items[$0].ref == ref }.map { (s, $0) } }
            guard holders.count == 1, let (s, i) = holders.first else { return nil }
            return .itemAdd(sections[s].items[i], section: sections[s].id, index: i)
        case let .sectionAdd(section, _):
            guard self.section(section.id) == nil, section.items.count == 1, let item = section.items.first else { return nil }
            return .itemRemove(item.id)
        default:
            return nil
        }
    }

    /// One-time move of legacy pinned workspaces (`workspace-pin-v1`) into
    /// tiles: one op per ref in order, each planned against the document
    /// the earlier ones leave, skipping refs the top region already shows
    /// (a tile or a top row). Lossless: nothing is removed. `labels` are the
    /// workspaces' names, stored with their tiles.
    public func legacyPinMigrationOps(_ refs: [LayoutItemRef], labels: [LayoutItemRef: String] = [:]) -> [SidebarLayoutOp] {
        guard !refs.isEmpty else { return [] }
        let pins = refs.map { SidebarLayoutReducer.PinRef(ref: $0, label: labels[$0], newItem: .mint()) }
        // One Rust planner call (RFD 0226 row 2), where the Swift fold paid one whole-document reduce per ref.
        if let ops = SidebarLayoutReducer.plan(.legacyPins(self, pins)).ops { return ops }
        var document = self
        var ops: [SidebarLayoutOp] = []
        for pin in pins where !document.isOnTop(pin.ref) {
            guard let op = document.pinOp(pin.ref, label: pin.label, newItem: pin.newItem),
                  case .success(let next) = SidebarLayoutReducer.reduce(document, op) else { continue }
            ops.append(op)
            document = next
        }
        return ops
    }
}

extension SidebarLayoutDocument {
    /// The first top-region item showing `ref` in `room` (the tile or top
    /// row the selection marks while the window shows that workspace).
    public func topItem(for ref: LayoutItemRef, room: String?) -> LayoutItem? {
        sections(in: .top, room: room).lazy.flatMap(\.items).first { $0.ref == ref }
    }
}
