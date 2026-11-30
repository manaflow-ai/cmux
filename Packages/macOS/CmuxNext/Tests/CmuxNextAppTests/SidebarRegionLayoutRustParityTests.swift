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

        func layouts(look: SectionsLookVariant, width: CGFloat) -> (rust: SidebarRegionLayout, swift: SidebarRegionLayout) {
            let collapsed = Set(collapsed.map(LayoutSectionID.init))
            let labels = Dictionary(uniqueKeysWithValues: labelWidths.map { (LayoutItemID($0.key), $0.value) })
            let apps = Dictionary(uniqueKeysWithValues: appHeights.map { (LayoutSectionID($0.key), $0.value) })
            let icons = Dictionary(uniqueKeysWithValues: iconWidths.map { (LayoutItemID($0.key), $0.value) })
            let rust = SidebarRegionLayout.make(sections: sections, width: width, look: look, collapsed: collapsed,
                                                metrics: metrics.value, labelWidths: labels, appHeights: apps, iconWidths: icons)
            let swift = LegacySidebarRegion.make(sections: sections, width: width, look: look, collapsed: collapsed,
                                                 metrics: metrics.value, labelWidths: labels, appHeights: apps, iconWidths: icons)
            return (rust, swift)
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

    static func vectors() throws -> Vectors {
        // Tests/CmuxNextAppTests/<file> -> repository root.
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        let file = url.appending(path: "schemas/sidebar-region-layout/vectors.json")
        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: file))
    }

    @Test func everyVectorLaysOutAsTheSwiftDidInEveryLookAndWidth() throws {
        let vectors = try Self.vectors()
        #expect(vectors.regions.count > 100)
        for (index, region) in vectors.regions.enumerated() {
            let look = try #require(SectionsLookVariant(rawValue: region.look), "vector \(index) look \(region.look)")
            let own = region.layouts(look: look, width: region.width)
            #expect(own.rust == region.reply.layout.swiftValue, "vector \(index): the Rust layout is not the golden reply")
            #expect(own.rust == own.swift, "vector \(index): the Rust layout is not the Swift one")
            for other in SectionsLookVariant.allCases {
                for width in [0, 48, 120.5, region.width, 333] as [CGFloat] {
                    let pair = region.layouts(look: other, width: width)
                    #expect(pair.rust == pair.swift, "vector \(index) in \(other) at \(width): the Rust layout is not the Swift one")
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
