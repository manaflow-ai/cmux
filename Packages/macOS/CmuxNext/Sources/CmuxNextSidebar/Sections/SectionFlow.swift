import Foundation

/// How a section's items flow in a band: the inline and grid arrangements (and the tray and lines-icons looks).
/// The Rust op `sidebar_region_layout` places them; the views read the mode to style an item.
nonisolated enum SectionFlow {
    enum Mode: Hashable {
        /// Tiles in columns (nil = as many as fit).
        case grid(columns: Int?)
        /// Large labeled tiles in columns (nil = as many as fit).
        case tiles(columns: Int?)
        /// One line; labels while they fit unless `iconsOnly`.
        case inline(iconsOnly: Bool)
    }

    /// The mode `section` uses in `look`, or nil for rows (always nil for the
    /// pinned section). Precedence: the section's own arrangement when it is
    /// inline or grid; otherwise (a list, the default) the tray and
    /// lines-icons looks tile built-in sections. The look only styles; it
    /// never overrides a choice.
    static func mode(_ section: LayoutSection, look: SectionsLookVariant) -> Mode? {
        // Pinned workspaces are rows whatever a stored document says: a grid saved before
        // 2026-10-26 drew them as square tiles (user: "look like normal workspaces").
        if section.id.rawValue == SidebarDocStore.pinnedSection { return nil }
        switch section.arrangement.layout {
        case .inline: return .inline(iconsOnly: false)
        case .grid: return .grid(columns: section.arrangement.columns)
        case .tiles: return .tiles(columns: section.arrangement.columns)
        case .list: break
        }
        switch look.tiling(section) {
        case .grid: return .grid(columns: nil)
        case .buttons: return .inline(iconsOnly: true)
        case nil: return nil
        }
    }
}
