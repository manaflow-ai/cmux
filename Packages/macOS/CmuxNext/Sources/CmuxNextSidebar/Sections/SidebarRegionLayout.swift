public import CoreGraphics
import Foundation

/// Sizes the region layout reads; filled from `Metrics` at layout time so
/// density changes apply, and fixed in tests.
public nonisolated struct SidebarRegionMetrics: Hashable, Sendable {
    public var rowHeight: CGFloat
    public var headerHeight: CGFloat
    public var inset: CGFloat
    public var sectionGap: CGFloat
    public var padding: CGFloat
    public var cardPadding: CGFloat
    public var tileMinWidth: CGFloat
    public var tileHeight: CGFloat
    public var tileGap: CGFloat
    /// Width of one icon button (lines-icons look).
    public var iconButtonWidth: CGFloat
    /// Thickness of a section line (lines looks).
    public var lineWidth: CGFloat
    /// Height of one large labeled tile (the tiles arrangement).
    public var favoriteHeight: CGFloat
    /// Where the rows' glyphs sit, from a line's leading edge. When set, a
    /// line of icon-only items (the footer's avatar and gear) is
    /// row-height squares with no gap (unless the section sets one), the
    /// first glyph on this column (SIDEBAR-FOOTER-AND-SPACE-MENU F1). Nil
    /// keeps `iconButtonWidth` and `tileGap`.
    public var glyphColumn: CGFloat?
    /// A list block's edges (sidebar-v2): consecutive sections drawn in one
    /// list keep the band's spacing. Nil: `padding`. A leading separator
    /// draws in the top edge, as between two sections of one band.
    public var topPadding: CGFloat?
    public var bottomPadding: CGFloat?
    public var leadingSeparator = false
    /// How far a list row ends short of the region's right edge: a block in the sidebar's list takes the
    /// list rows' `SidebarStyle.rowTrailingTrim`, so a pinned row's pill ends where a workspace row's does.
    public var trailingTrim: CGFloat = 0
    /// The room between two consecutive rows of a list section: the sidebar list's own row gap
    /// (`SidebarDensityTokens.rowSpacing`), so Home and the pinned rows step down at the workspace rows' pitch
    /// (Lawrence 2026-11-11). 0 stacks the rows edge to edge.
    public var rowGap: CGFloat = 0

    public init(rowHeight: CGFloat, headerHeight: CGFloat, inset: CGFloat, sectionGap: CGFloat, padding: CGFloat,
                cardPadding: CGFloat, tileMinWidth: CGFloat, tileHeight: CGFloat, tileGap: CGFloat,
                iconButtonWidth: CGFloat? = nil, lineWidth: CGFloat = 1, favoriteHeight: CGFloat? = nil,
                glyphColumn: CGFloat? = nil) {
        self.glyphColumn = glyphColumn
        self.rowHeight = rowHeight
        self.headerHeight = headerHeight
        self.inset = inset
        self.sectionGap = sectionGap
        self.padding = padding
        self.cardPadding = cardPadding
        self.tileMinWidth = tileMinWidth
        self.tileHeight = tileHeight
        self.tileGap = tileGap
        self.iconButtonWidth = iconButtonWidth ?? rowHeight
        self.lineWidth = lineWidth
        self.favoriteHeight = favoriteHeight ?? rowHeight * 2 + tileGap
    }
}

/// One placed element of a region.
public nonisolated struct SidebarRegionRow: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case header(LayoutSectionID)
        case item(LayoutItemID, section: LayoutSectionID)
        /// An icon-only item: a grid tile or an inline icon button.
        case tile(LayoutItemID, section: LayoutSectionID)
        /// An inline item with icon and label.
        case chip(LayoutItemID, section: LayoutSectionID)
        /// The content of an app's section (`SectionContent.app`).
        case app(LayoutSectionID)
    }

    public var kind: Kind
    public var frame: CGRect
}

/// Frames of a pinned region's sections: rows, headers, icon tiles, card
/// backgrounds, section lines and each section's full frame. Pure, so
/// every look is tested without views.
public nonisolated struct SidebarRegionLayout: Hashable, Sendable {
    public var rows: [SidebarRegionRow]
    /// Card backgrounds (card look only), one per section.
    public var cards: [CGRect]
    /// Indices into `cards` of tiles sections, which take a stronger step.
    public var tiledCards: Set<Int> = []
    /// The section of each card, in `cards` order (a view keeps a card's layer by its section).
    public var cardSections: [LayoutSectionID] = []
    /// Lines between sections (lines looks).
    public var separators: [CGRect]
    /// The key of each line, in `separators` order: the section below it (`leadingSeparatorKey` for the first line).
    public var separatorKeys: [String] = []
    public static let leadingSeparatorKey = "leading"
    /// Each shown section's full-width frame, in order (the tonal step
    /// under `appearance.borders = none`).
    public var sectionFrames: [CGRect]
    /// The section of each frame, in `sectionFrames` order.
    public var sectionIDs: [LayoutSectionID] = []
    public var height: CGFloat
    /// Height of the first `maxRows` rows of each section (the content a
    /// pinned region shows before it scrolls), summed.
    public var cappedHeight: CGFloat

    public static let empty = SidebarRegionLayout(rows: [], cards: [], separators: [], sectionFrames: [], height: 0, cappedHeight: 0)

    public func row(at point: CGPoint) -> SidebarRegionRow? { rows.first { $0.frame.contains(point) } }

    /// The band's frames, laid out by the Rust op `sidebar_region_layout` (cmux-layout-reducer
    /// `sidebar_region_layout.rs`); empty when the bridge refuses the request.
    public static func make(sections: [LayoutSection], width: CGFloat, look: SectionsLookVariant,
                            collapsed: Set<LayoutSectionID>, metrics m: SidebarRegionMetrics,
                            labelWidths: [LayoutItemID: CGFloat] = [:], appHeights: [LayoutSectionID: CGFloat] = [:],
                            iconWidths: [LayoutItemID: CGFloat] = [:],
                            memo: SidebarRegionLayoutMemo? = nil) -> SidebarRegionLayout {
        let key = SidebarRegionLayoutMemo.Key(sections: sections, width: width, look: look, collapsed: collapsed, metrics: m,
                                              labelWidths: labelWidths, appHeights: appHeights, iconWidths: iconWidths)
        if let hit = memo?.layout(for: key) { return hit }
        let request = RustSidebarRegion.Request(sections: sections, width: width, look: look, collapsed: collapsed, metrics: m,
                                                labelWidths: labelWidths, appHeights: appHeights, iconWidths: iconWidths)
        guard let reply = RustSidebarClient.call(RustSidebarRegion.layoutOp, request, as: RustSidebarRegion.Reply.self) else { return .empty }
        let layout = reply.layout.swiftValue
        memo?.store(layout, for: key)
        return layout
    }

    /// A tiles section sits on its own card in every look, and every section does in the card look.
    static func isCarded(_ section: LayoutSection, look: SectionsLookVariant) -> Bool {
        if look == .card { return true }
        if case .tiles = SectionFlow.mode(section, look: look) { return true }
        return false
    }

    /// How far `section`'s list rows end short of its header's right edge: `metrics.trailingTrim`, none on a card (its
    /// rows keep the card's width). The header centers its chevron on its rows' trailing column with it.
    static func itemTrailingTrim(_ section: LayoutSection, look: SectionsLookVariant, metrics: SidebarRegionMetrics) -> CGFloat {
        isCarded(section, look: look) ? 0 : metrics.trailingTrim
    }
}

extension SidebarLayoutDocument {
    /// App-contributed sections that belong to one pinned region. The
    /// bottom band intentionally projects only these sections: ordinary
    /// item sections stored in the bottom region remain hidden for the
    /// cx-n0i9 layout decision.
    public nonisolated func appSections(in region: SidebarRegion, room: String?) -> [LayoutSection] {
        sections(in: region, room: room).filter { $0.content == .app }
    }

    /// The item sections drawn above and below the workspace list in
    /// `room`, in region order (top, middle, bottom) split at the
    /// workspaces section. Items sections in the middle region draw in the
    /// band next to the list; they scroll with it in phase 5
    /// (plans/cmux-next/sidebar-sections.md 8). Pure, so the rail's
    /// nonisolated layout reads it too.
    public nonisolated func bands(room: String?) -> (above: [LayoutSection], below: [LayoutSection]) {
        let ordered = SidebarRegion.allCases.flatMap { sections(in: $0, room: room) }
        guard let split = ordered.firstIndex(where: { $0.content == .workspaces }) else { return (ordered, []) }
        return (Array(ordered[..<split]), Array(ordered[(split + 1)...]))
    }
}

extension Array where Element == LayoutSection {
    /// These sections without the items in `hidden` (items that draw
    /// nothing, such as a hidden app's); the layout keeps them.
    public func hidingItems(_ hidden: Set<LayoutItemID>) -> [LayoutSection] {
        presenting(hidingItems: hidden, apps: [])
    }

    /// What draws: no section and no item of a suppressed app (no
    /// placeholder either: hiding an app is a choice, not an error), and no
    /// item in `hidden`. The layout keeps every place, so unhiding an app
    /// brings its sections and items back where they were.
    public func presenting(hidingItems hidden: Set<LayoutItemID>, apps: Set<String>) -> [LayoutSection] {
        guard !hidden.isEmpty || !apps.isEmpty else { return self }
        return compactMap { section in
            if let app = section.owningAppID, apps.contains(app) { return nil }
            var section = section
            section.items.removeAll { hidden.contains($0.id) || $0.owningAppID.map(apps.contains) == true }
            return section
        }
    }
}
