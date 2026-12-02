import CoreGraphics

/// What a region drag moves: one item, or a section by its header.
nonisolated enum SidebarRegionDragSubject: Hashable, Sendable {
    case item(LayoutItemID)
    case section(LayoutSectionID)
}

/// The in-place reorder of the item sections (R77), the same model as the
/// workspace list: the region shows the shown sections with the move
/// already applied, and the drop sends one layout op for that order.
/// The rule is "take the place of what is under the pointer": over its own
/// (moved) slot nothing changes, so the order never flips back and forth.
nonisolated enum SidebarRegionReorder {
    /// The ordinary document move for an app section dropped in a pinned
    /// band's shown order. Hidden sections keep their document positions
    /// (Rust `app_section_move_op`).
    static func appSectionMove(_ id: LayoutSectionID, to region: SidebarRegion, before next: LayoutSectionID?,
                               shown: [LayoutSection], document: SidebarLayoutDocument) -> SidebarLayoutOp? {
        SidebarLayoutReducer.plan(.appSectionMove(id, region, before: next, shown: shown, document)).op
    }

    /// `sections` with `subject` moved to the slot under `point` in
    /// `display` (the layout of `sections`), or nil when nothing moves
    /// (Rust op `sidebar_region_sections`, `move`).
    static func move(_ subject: SidebarRegionDragSubject, at point: CGPoint, display: SidebarRegionLayout,
                            sections: [LayoutSection]) -> [LayoutSection]? {
        RustSidebarRegion.move(subject, at: point, display: display, sections: sections)
    }

    /// The layout op that gives the document the order of `shown` (the
    /// sections the region shows, hidden items left out): `subject` goes
    /// before the shown neighbor that follows it, or last (Rust `region_move_op`).
    static func op(for subject: SidebarRegionDragSubject, shown: [LayoutSection], document: SidebarLayoutDocument) -> SidebarLayoutOp? {
        SidebarLayoutReducer.plan(.regionMove(subject, shown: shown, document)).op
    }

    /// The item a row shows, with its section.
    static func item(of row: SidebarRegionRow) -> (LayoutItemID, LayoutSectionID)? {
        switch row.kind {
        case let .item(id, section), let .tile(id, section), let .chip(id, section): (id, section)
        case .header, .app: nil
        }
    }

    /// The union of a section's rows (header, items, app content) (Rust op `sidebar_region_sections`, `frame`).
    static func frame(of section: LayoutSectionID, in layout: SidebarRegionLayout) -> CGRect? {
        RustSidebarRegion.frame(of: section, in: layout)
    }
}

extension SidebarLayoutOp {
    /// Expand a visible row move into the saved layout's index space
    /// (Rust `translating_hidden_item_index`).
    public func translatingHiddenItemIndex(from projected: SidebarLayoutDocument,
                                          to stored: SidebarLayoutDocument) -> SidebarLayoutOp {
        SidebarLayoutReducer.plan(.translateHiddenIndex(self, projected: projected, stored: stored)).op ?? self
    }
}
