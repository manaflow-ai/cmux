import CoreGraphics
import Foundation

/// The wire of the Rust ops `sidebar_region_layout` and `sidebar_band_heights`
/// (cmux-layout-reducer `sidebar_region_layout.rs`): snake_case keys, sections in the layout document's own shape.
nonisolated enum RustSidebarRegion {
    static let layoutOp = "sidebar_region_layout", heightsOp = "sidebar_band_heights"

    struct Rect: Decodable {
        var x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat

        var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }

    struct Metrics: Encodable {
        var rowHeight: CGFloat, headerHeight: CGFloat, inset: CGFloat, sectionGap: CGFloat, padding: CGFloat
        var cardPadding: CGFloat, tileMinWidth: CGFloat, tileHeight: CGFloat, tileGap: CGFloat
        var iconButtonWidth: CGFloat, lineWidth: CGFloat, favoriteHeight: CGFloat
        var glyphColumn: CGFloat?, topPadding: CGFloat?, bottomPadding: CGFloat?
        var leadingSeparator: Bool, trailingTrim: CGFloat, rowGap: CGFloat

        enum CodingKeys: String, CodingKey {
            case rowHeight = "row_height", headerHeight = "header_height", inset, sectionGap = "section_gap", padding
            case cardPadding = "card_padding", tileMinWidth = "tile_min_width", tileHeight = "tile_height", tileGap = "tile_gap"
            case iconButtonWidth = "icon_button_width", lineWidth = "line_width", favoriteHeight = "favorite_height"
            case glyphColumn = "glyph_column", topPadding = "top_padding", bottomPadding = "bottom_padding"
            case leadingSeparator = "leading_separator", trailingTrim = "trailing_trim", rowGap = "row_gap"
        }

        init(_ m: SidebarRegionMetrics) {
            rowHeight = m.rowHeight; headerHeight = m.headerHeight; inset = m.inset; sectionGap = m.sectionGap
            padding = m.padding; cardPadding = m.cardPadding; tileMinWidth = m.tileMinWidth; tileHeight = m.tileHeight
            tileGap = m.tileGap; iconButtonWidth = m.iconButtonWidth; lineWidth = m.lineWidth; favoriteHeight = m.favoriteHeight
            glyphColumn = m.glyphColumn; topPadding = m.topPadding; bottomPadding = m.bottomPadding
            leadingSeparator = m.leadingSeparator; trailingTrim = m.trailingTrim; rowGap = m.rowGap
        }
    }

    /// A row: `kind` (header, item, tile, chip, app), its item (none for a header or an app) and its section.
    struct Row: Decodable {
        var kind: String
        var item: String?
        var section: String
        var frame: Rect

        var swiftValue: SidebarRegionRow? {
            let s = LayoutSectionID(section)
            let placed: SidebarRegionRow.Kind? = switch (kind, item.map(LayoutItemID.init)) {
            case ("header", _): .header(s)
            case ("app", _): .app(s)
            case let ("item", id?): .item(id, section: s)
            case let ("tile", id?): .tile(id, section: s)
            case let ("chip", id?): .chip(id, section: s)
            default: nil
            }
            return placed.map { SidebarRegionRow(kind: $0, frame: frame.cgRect) }
        }
    }

    struct Layout: Decodable {
        var rows: [Row], cards: [Rect], tiledCards: [Int], cardSections: [String]
        var separators: [Rect], separatorKeys: [String], sectionFrames: [Rect], sectionIDs: [String]
        var height: CGFloat, cappedHeight: CGFloat

        enum CodingKeys: String, CodingKey {
            case rows, cards, tiledCards = "tiled_cards", cardSections = "card_sections", separators
            case separatorKeys = "separator_keys", sectionFrames = "section_frames", sectionIDs = "section_ids"
            case height, cappedHeight = "capped_height"
        }

        var swiftValue: SidebarRegionLayout {
            var layout = SidebarRegionLayout(rows: rows.compactMap(\.swiftValue), cards: cards.map(\.cgRect),
                                             separators: separators.map(\.cgRect), sectionFrames: sectionFrames.map(\.cgRect),
                                             height: height, cappedHeight: cappedHeight)
            layout.tiledCards = Set(tiledCards)
            layout.cardSections = cardSections.map(LayoutSectionID.init)
            layout.separatorKeys = separatorKeys
            layout.sectionIDs = sectionIDs.map(LayoutSectionID.init)
            return layout
        }
    }

    struct Request: Encodable {
        var sections: [LayoutSection]
        var width: CGFloat
        var look: String
        var collapsed: [String]
        var metrics: Metrics
        var labelWidths: [String: CGFloat], appHeights: [String: CGFloat], iconWidths: [String: CGFloat]

        enum CodingKeys: String, CodingKey {
            case sections, width, look, collapsed, metrics
            case labelWidths = "label_widths", appHeights = "app_heights", iconWidths = "icon_widths"
        }

        init(sections: [LayoutSection], width: CGFloat, look: SectionsLookVariant, collapsed: Set<LayoutSectionID>,
             metrics: SidebarRegionMetrics, labelWidths: [LayoutItemID: CGFloat], appHeights: [LayoutSectionID: CGFloat],
             iconWidths: [LayoutItemID: CGFloat]) {
            self.sections = sections
            self.width = width
            self.look = look.rawValue
            self.collapsed = collapsed.map(\.rawValue).sorted()
            self.metrics = Metrics(metrics)
            self.labelWidths = Dictionary(labelWidths.map { ($0.key.rawValue, $0.value) }, uniquingKeysWith: { a, _ in a })
            self.appHeights = Dictionary(appHeights.map { ($0.key.rawValue, $0.value) }, uniquingKeysWith: { a, _ in a })
            self.iconWidths = Dictionary(iconWidths.map { ($0.key.rawValue, $0.value) }, uniquingKeysWith: { a, _ in a })
        }
    }

    struct Reply: Decodable { var layout: Layout }

    struct BandHeights: Encodable {
        var aboveCapped: CGFloat, belowCapped: CGFloat, available: CGFloat
        var pinnedBandsScroll: Bool, topBandMaxShare: Double, bottomBandMaxShare: Double
        var minimumList: CGFloat, bandFloor: CGFloat

        enum CodingKeys: String, CodingKey {
            case aboveCapped = "above_capped", belowCapped = "below_capped", available
            case pinnedBandsScroll = "pinned_bands_scroll", topBandMaxShare = "top_band_max_share"
            case bottomBandMaxShare = "bottom_band_max_share", minimumList = "minimum_list", bandFloor = "band_floor"
        }
    }

    struct Heights: Decodable { var above: CGFloat, below: CGFloat }
}
