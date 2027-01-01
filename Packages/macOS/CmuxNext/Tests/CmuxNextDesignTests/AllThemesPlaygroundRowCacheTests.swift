import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxTheme
import Testing

@MainActor
@Suite struct AllThemesPlaygroundRowCacheTests {
    private static func makeEntry(name: String, isDark: Bool, inkHex: UInt32, surfaceHex: UInt32) -> AllThemesPlaygroundEntry {
        let samples = [
            ThemeElementSample(
                element: .title,
                ground: .window,
                ink: ThemeRGB(hex: inkHex),
                surface: ThemeRGB(hex: surfaceHex),
                minimum: ThemeTokens.minimumTextContrast,
                followsSystemAppearance: false
            ),
            ThemeElementSample(
                element: .dotUnread,
                ground: .window,
                ink: ThemeRGB(hex: inkHex),
                surface: ThemeRGB(hex: surfaceHex),
                minimum: ThemeTokens.minimumMarkContrast,
                followsSystemAppearance: false
            ),
        ]
        return AllThemesPlaygroundEntry(
            name: name,
            isDark: isDark,
            background: ThemeRGB(hex: surfaceHex),
            foreground: ThemeRGB(hex: inkHex),
            samples: samples
        )
    }

    private static func drawOffscreen(_ row: AllThemesPlaygroundRow) throws {
        let rep = try #require(row.bitmapImageRepForCachingDisplay(in: row.bounds))
        row.cacheDisplay(in: row.bounds, to: rep)
    }

    @Test func playgroundRowCachesAttributedStringsAndSizesAcrossRedrawsAndInvalidatesOnEntryOrDensityChange() throws {
        _ = NSApplication.shared
        let compact = DensityPreset.compact.tokens
        let roomy = DensityTokens(id: "roomy-playground-test", name: "Roomy", level: 1.75, spacing: 1.25, fontSize: 18)

        let entryA = Self.makeEntry(name: "Paper", isDark: false, inkHex: 0x111111, surfaceHex: 0xFFFFFF)
        let entryB = Self.makeEntry(name: "Midnight", isDark: true, inkHex: 0xEEEEEE, surfaceHex: 0x181818)

        let row = AllThemesPlaygroundRow(identifier: AllThemesPlaygroundRow.reuseIdentifier)
        row.frame = NSRect(x: 0, y: 0, width: 640, height: 80)
        var cacheBuilds = 0
        row.onBuildRenderCache = { cacheBuilds += 1 }

        try DensityTokens.$scoped.withValue(compact) {
            row.entry = entryA
            try Self.drawOffscreen(row)
            try Self.drawOffscreen(row)
            #expect(cacheBuilds == 1)

            // Changing entry invalidates render cache.
            row.entry = entryB
            try Self.drawOffscreen(row)
            try Self.drawOffscreen(row)
            #expect(cacheBuilds == 2)
        }

        // Changing density/typography scale invalidates render cache for same entry.
        try DensityTokens.$scoped.withValue(roomy) {
            try Self.drawOffscreen(row)
            try Self.drawOffscreen(row)
            #expect(cacheBuilds == 3)
        }

        // Clearing entry drops cache so re-assigning rebuilds cleanly.
        row.entry = nil
        try DensityTokens.$scoped.withValue(roomy) {
            row.entry = entryB
            try Self.drawOffscreen(row)
            #expect(cacheBuilds == 4)
        }
    }
}
