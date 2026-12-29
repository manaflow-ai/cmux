import AppKit
@testable import CmuxNextMacScreen
import Testing

@MainActor @Suite struct MacScreenLabelCacheTests {
    @Test func reusesStyledAttributedTextAcrossUnchangedColorAppliesAndRebuildsOnThemeChange() throws {
        let label = MacScreenText(
            "Press Esc to release pointer",
            font: NSFont.systemFont(ofSize: 12),
            ink: \.secondary,
            emphasizedRuns: ["Esc"]
        )
        var colors = MacScreenColors()
        colors.secondary = NSColor(srgbRed: 0.7, green: 0.7, blue: 0.7, alpha: 1)
        colors.primary = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

        label.apply(colors)
        let first = try #require(label.cachedStyledText?.attributed)

        label.apply(colors)
        let second = try #require(label.cachedStyledText?.attributed)
        #expect(first === second)

        colors.primary = NSColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1)
        label.apply(colors)
        let updated = try #require(label.cachedStyledText?.attributed)
        #expect(updated !== first)
    }
}
