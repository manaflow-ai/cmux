import CmuxNextDesign
@testable import CmuxNextSidebar
import CoreGraphics
import Foundation
import Testing

/// The Rust op `sidebar_region_layout` lays the sidebar's pinned bands out as the Swift did before it moved there
/// (LegacySidebarRegionLayout.swift): every golden vector in `schemas/sidebar-region-layout/vectors.json`, in its own
/// look and every other look at several widths, gives the Swift copy's layout exactly, and `sidebar_band_heights`
/// gives the Swift copy's band heights.
@Suite struct SidebarRegionLayoutRustParityTests {
    struct Metrics: Decodable {
        var rowHeight: CGFloat, headerHeight: CGFloat, inset: CGFloat, sectionGap: CGFloat, padding: CGFloat
        var cardPadding: CGFloat, tileMinWidth: CGFloat, tileHeight: CGFloat, tileGap: CGFloat
        var iconButtonWidth: CGFloat?, lineWidth: CGFloat?, favoriteHeight: CGFloat?, glyphColumn: CGFloat?
        var topPadding: CGFloat?, bottomPadding: CGFloat?, leadingSeparator: Bool?, trailingTrim: CGFloat?, rowGap: CGFloat?

        enum CodingKeys: String, CodingKey {
            case rowHeight = "row_height", headerHeight = "header_height", inset, sectionGap = "section_gap", padding
            case cardPadding = "card_padding", tileMinWidth = "tile_min_width", tileHeight = "tile_height", tileGap = "tile_gap"
            case iconButtonWidth = "icon_button_width", lineWidth = "line_width", favoriteHeight = "favorite_height"
            case glyphColumn = "glyph_column", topPadding = "top_padding", bottomPadding = "bottom_padding"
            case leadingSeparator = "leading_separator", trailingTrim = "trailing_trim", rowGap = "row_gap"
        }

        var value: SidebarRegionMetrics {
            var m = SidebarRegionMetrics(rowHeight: rowHeight, headerHeight: headerHeight, inset: inset, sectionGap: sectionGap,
                                         padding: padding, cardPadding: cardPadding, tileMinWidth: tileMinWidth,
                                         tileHeight: tileHeight, tileGap: tileGap, iconButtonWidth: iconButtonWidth,
                                         lineWidth: lineWidth ?? 1, favoriteHeight: favoriteHeight, glyphColumn: glyphColumn)
            m.topPadding = topPadding
            m.bottomPadding = bottomPadding
            m.leadingSeparator = leadingSeparator ?? false
            m.trailingTrim = trailingTrim ?? 0
            m.rowGap = rowGap ?? 0
            return m
        }
    }

    struct Region: Decodable {
        var sections: [LayoutSection], width: CGFloat, look: String, collapsed: [String], metrics: Metrics
        var labelWidths: [String: CGFloat], appHeights: [String: CGFloat], iconWidths: [String: CGFloat]
        var reply: RustSidebarRegion.Reply

        enum CodingKeys: String, CodingKey {
            case sections, width, look, collapsed, metrics, reply
            case labelWidths = "label_widths", appHeights = "app_heights", iconWidths = "icon_widths"
        }

        private var collapsedIDs: Set<LayoutSectionID> { Set(collapsed.map(LayoutSectionID.init)) }
        private var labels: [LayoutItemID: CGFloat] { Dictionary(uniqueKeysWithValues: labelWidths.map { (LayoutItemID($0.key), $0.value) }) }
        private var apps: [LayoutSectionID: CGFloat] { Dictionary(uniqueKeysWithValues: appHeights.map { (LayoutSectionID($0.key), $0.value) }) }
        private var icons: [LayoutItemID: CGFloat] { Dictionary(uniqueKeysWithValues: iconWidths.map { (LayoutItemID($0.key), $0.value) }) }

        func rustLayout(look: SectionsLookVariant, width: CGFloat) -> SidebarRegionLayout {
            SidebarRegionLayout.make(sections: sections, width: width, look: look, collapsed: collapsedIDs,
                                     metrics: metrics.value, labelWidths: labels, appHeights: apps, iconWidths: icons)
        }

        func swiftLayout(look: SectionsLookVariant, width: CGFloat, iconOnlyListRows: Bool) -> SidebarRegionLayout {
            LegacySidebarRegion.make(sections: sections, width: width, look: look, collapsed: collapsedIDs,
                                     metrics: metrics.value, labelWidths: labels, appHeights: apps, iconWidths: icons,
                                     iconOnlyListRows: iconOnlyListRows)
        }
    }

    struct Band: Decodable {
        var aboveCapped: CGFloat, belowCapped: CGFloat, available: CGFloat, pinnedBandsScroll: Bool
        var topBandMaxShare: Double, bottomBandMaxShare: Double, minimumList: CGFloat, bandFloor: CGFloat
        var heights: RustSidebarRegion.Heights

        enum CodingKeys: String, CodingKey {
            case aboveCapped = "above_capped", belowCapped = "below_capped", available, heights
            case pinnedBandsScroll = "pinned_bands_scroll", topBandMaxShare = "top_band_max_share"
            case bottomBandMaxShare = "bottom_band_max_share", minimumList = "minimum_list", bandFloor = "band_floor"
        }
    }

    struct Vectors: Decodable {
        var regions: [Region]
        var bandHeights: [Band]

        enum CodingKeys: String, CodingKey { case regions, bandHeights = "band_heights" }
    }

    private static var repositoryRoot: URL {
        // Tests/CmuxNextAppTests/<file> -> repository root.
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        return url
    }

    static func vectors() throws -> Vectors {
        let file = repositoryRoot.appending(path: "schemas/sidebar-region-layout/vectors.json")
        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: file))
    }

    private static func pinSupportsIconOnlyListRows() throws -> Bool {
        struct Pin: Decodable { var url: URL }
        let file = repositoryRoot.appending(path: "Packages/macOS/CmuxNext/app-ffi-pin.json")
        let pin = try JSONDecoder().decode(Pin.self, from: Data(contentsOf: file))
        // This release predates the icon-only list rows in #79021. The Rust suite needs
        // the updated vectors to pass before the app FFI release can move past this pin.
        return pin.url.deletingLastPathComponent().lastPathComponent != "cmux-app-ffi-130d608c671b99356072bcbfa61b93b7b233f8cc"
    }

    @Test func everyVectorLaysOutAsTheSwiftDidInEveryLookAndWidth() throws {
        let vectors = try Self.vectors()
        let iconOnlyListRows = try Self.pinSupportsIconOnlyListRows()
        #expect(vectors.regions.count > 100)
        for (index, region) in vectors.regions.enumerated() {
            let look = try #require(SectionsLookVariant(rawValue: region.look), "vector \(index) look \(region.look)")
            let current = region.swiftLayout(look: look, width: region.width, iconOnlyListRows: true)
            #expect(current == region.reply.layout.swiftValue, "vector \(index): the current Swift layout differs from the golden reply")
            for other in SectionsLookVariant.allCases {
                for width in [0, 48, 120.5, region.width, 333] as [CGFloat] {
                    let rust = region.rustLayout(look: other, width: width)
                    let swift = region.swiftLayout(look: other, width: width, iconOnlyListRows: iconOnlyListRows)
                    #expect(rust == swift, "vector \(index) in \(other) at \(width): the pinned Rust layout differs from its Swift reference")
                }
            }
        }
    }

    @Test func everyBandHeightsVectorResolvesAsTheSwiftDid() throws {
        let vectors = try Self.vectors()
        #expect(vectors.bandHeights.count > 100)
        for (index, band) in vectors.bandHeights.enumerated() {
            var p = SidebarSectionsPreferences()
            p.pinnedBandsScroll = band.pinnedBandsScroll
            p.topBandMaxShare = band.topBandMaxShare
            p.bottomBandMaxShare = band.bottomBandMaxShare
            let above = SidebarRegionLayout(rows: [], cards: [], separators: [], sectionFrames: [], height: band.aboveCapped,
                                            cappedHeight: band.aboveCapped)
            let below = SidebarRegionLayout(rows: [], cards: [], separators: [], sectionFrames: [], height: band.belowCapped,
                                            cappedHeight: band.belowCapped)
            let rust = SidebarBandHeights.resolve(above: above, below: below, available: band.available, preferences: p,
                                                  minimumList: band.minimumList, bandFloor: band.bandFloor)
            let swift = LegacySidebarRegion.bandHeights(above: above, below: below, available: band.available, preferences: p,
                                                        minimumList: band.minimumList, bandFloor: band.bandFloor)
            #expect(rust.above == band.heights.above && rust.below == band.heights.below, "band vector \(index): \(rust)")
            #expect(rust.above == swift.above && rust.below == swift.below, "band vector \(index): Rust \(rust), Swift \(swift)")
        }
    }
}
