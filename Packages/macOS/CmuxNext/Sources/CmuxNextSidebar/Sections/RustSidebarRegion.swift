import CoreGraphics
import Foundation

/// The wire of the Rust ops `sidebar_region_layout` and `sidebar_band_heights`
/// (cmux-layout-reducer `sidebar_region_layout.rs`) and `sidebar_region_sections`
/// (`sidebar_region_sections.rs`): snake_case keys, sections in the layout document's own shape.
nonisolated enum RustSidebarRegion {
    static let layoutOp = "sidebar_region_layout", heightsOp = "sidebar_band_heights", sectionsOp = "sidebar_region_sections"

    struct Rect: Codable {
        var x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat

        var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

        init(_ r: CGRect) { x = r.origin.x; y = r.origin.y; width = r.size.width; height = r.size.height }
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
    struct Row: Codable {
        var kind: String
        var item: String?
        var section: String
        var frame: Rect

        init(_ row: SidebarRegionRow) {
            frame = Rect(row.frame)
            switch row.kind {
            case let .header(s): (kind, item, section) = ("header", nil, s.rawValue)
            case let .app(s): (kind, item, section) = ("app", nil, s.rawValue)
            case let .item(id, s): (kind, item, section) = ("item", id.rawValue, s.rawValue)
            case let .tile(id, s): (kind, item, section) = ("tile", id.rawValue, s.rawValue)
            case let .chip(id, s): (kind, item, section) = ("chip", id.rawValue, s.rawValue)
            }
        }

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

    struct Layout: Codable {
        var rows: [Row], cards: [Rect], tiledCards: [Int], cardSections: [String]
        var separators: [Rect], separatorKeys: [String], sectionFrames: [Rect], sectionIDs: [String]
        var height: CGFloat, cappedHeight: CGFloat

        init(_ l: SidebarRegionLayout) {
            rows = l.rows.map(Row.init); cards = l.cards.map(Rect.init); tiledCards = l.tiledCards.sorted()
            cardSections = l.cardSections.map(\.rawValue); separators = l.separators.map(Rect.init)
            separatorKeys = l.separatorKeys; sectionFrames = l.sectionFrames.map(Rect.init)
            sectionIDs = l.sectionIDs.map(\.rawValue); height = l.height; cappedHeight = l.cappedHeight
        }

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

    /// A question to `sidebar_region_sections`: `rule` names it, and each rule sends only its own fields.
    struct SectionsRequest: Encodable {
        var rule: String
        var sections: [LayoutSection]?
        var room: String?
        var region: SidebarRegion?
        var hidden: [String]?
        var apps: [String]?
        var subject: Subject?
        var x: CGFloat?
        var y: CGFloat?
        var layout: Layout?
        var section: String?
    }

    /// A region drag's subject: `{"item": id}` or `{"section": id}`.
    struct Subject: Encodable {
        var item: String?
        var section: String?

        init(_ subject: SidebarRegionDragSubject) {
            switch subject {
            case let .item(id): item = id.rawValue
            case let .section(id): section = id.rawValue
            }
        }
    }

    struct SectionsReply: Decodable { var sections: [LayoutSection]?, below: [LayoutSection]?, frame: Rect? }

    static func ask(_ request: SectionsRequest) -> SectionsReply? {
        RustSidebarClient.call(sectionsOp, request, as: SectionsReply.self)
    }

    static func bands(_ sections: [LayoutSection], room: String?) -> (above: [LayoutSection], below: [LayoutSection]) {
        guard let reply = ask(SectionsRequest(rule: "bands", sections: sections, room: room)) else { return ([], []) }
        return (reply.sections ?? [], reply.below ?? [])
    }

    static func appSections(_ sections: [LayoutSection], region: SidebarRegion, room: String?) -> [LayoutSection] {
        ask(SectionsRequest(rule: "app_sections", sections: sections, room: room, region: region))?.sections ?? []
    }

    static func presenting(_ sections: [LayoutSection], hidden: Set<LayoutItemID>, apps: Set<String>) -> [LayoutSection]? {
        ask(SectionsRequest(rule: "presenting", sections: sections, hidden: hidden.map(\.rawValue).sorted(),
                            apps: apps.sorted()))?.sections
    }

    static func move(_ subject: SidebarRegionDragSubject, at point: CGPoint, display: SidebarRegionLayout,
                     sections: [LayoutSection]) -> [LayoutSection]? {
        ask(SectionsRequest(rule: "move", sections: sections, subject: Subject(subject), x: point.x, y: point.y,
                            layout: Layout(display)))?.sections
    }

    static func frame(of section: LayoutSectionID, in layout: SidebarRegionLayout) -> CGRect? {
        ask(SectionsRequest(rule: "frame", layout: Layout(layout), section: section.rawValue))?.frame?.cgRect
    }
}
