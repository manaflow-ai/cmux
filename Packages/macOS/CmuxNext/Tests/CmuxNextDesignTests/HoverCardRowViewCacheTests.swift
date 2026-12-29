import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct HoverCardRowViewCacheTests {
    @Test func cachesConfigureAndResolvedThemeColorsAcrossRepeatedUpdatesAndThemeChanges() {
        let row = HoverCardRowView()
        var configureCalls = 0
        var colorApplies = 0
        row.onConfigure = { configureCalls += 1 }
        row.onApplyColors = { colorApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(row)

        let image = NSImage(size: NSSize(width: 13, height: 13))
        let content = HoverCardRowContent(
            text: "Build pipeline",
            ink: .primary,
            lines: 1,
            status: "Passing",
            statusTone: .success,
            additions: 12,
            deletions: 3,
            accessory: .dot(.success)
        )

        row.configure(content, image: image)
        #expect(configureCalls == 1)
        #expect(colorApplies == 1)

        // Identical configure & theme pass hits both caches.
        row.configure(content, image: image)
        row.applyColors()
        row.viewDidChangeEffectiveAppearance()
        #expect(configureCalls == 1)
        #expect(colorApplies == 1)

        // Changing content invalidates configure cache.
        let updated = HoverCardRowContent(
            text: "Build pipeline (retry)",
            ink: .primary,
            lines: 2,
            status: "Passing",
            statusTone: .success,
            additions: 12,
            deletions: 3,
            accessory: .dot(.success)
        )
        row.configure(updated, image: image, wrapWidth: 220)
        #expect(configureCalls == 2)
        #expect(colorApplies == 1)

        // Switching light -> dark invalidates resolved color cache without re-running configure.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        row.applyColors()
        #expect(configureCalls == 2)
        #expect(colorApplies == 2)

        row.applyColors()
        #expect(colorApplies == 2)
    }
}
