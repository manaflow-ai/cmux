import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarSessionTreeViewsCacheTests {
    @Test func pullRequestBadgeCachesGlyphCountMeasurementLayoutAndThemeTint() {
        let view = SidebarPullRequestBadgeView(frame: NSRect(x: 0, y: 0, width: 64, height: 18))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var glyphLookups = 0
        var countMeasures = 0
        var configureWrites = 0
        var tintCalls = 0
        var layoutPasses = 0
        view.resolveGlyph = { _ in
            glyphLookups += 1
            return NSImage(size: NSSize(width: 12, height: 12))
        }
        view.measureCountSize = { label in
            countMeasures += 1
            return label.naturalSize
        }
        view.onConfigureWrite = { configureWrites += 1 }
        view.onTint = { tintCalls += 1 }
        view.onLayoutPass = { layoutPasses += 1 }

        let badge = SidebarPullRequestBadge(count: 3, status: .passing)
        view.configure(badge)
        #expect(configureWrites == 1)
        #expect(glyphLookups == 1)
        #expect(tintCalls == 1)

        // Repeat configure with identical badge skips writes, glyph lookup, and re-tint.
        view.configure(badge)
        #expect(configureWrites == 1)
        #expect(glyphLookups == 1)
        #expect(tintCalls == 1)

        // intrinsicContentSize and layout() share cached count measurement.
        _ = view.intrinsicContentSize
        #expect(countMeasures == 1)
        view.layout()
        #expect(countMeasures == 1)
        #expect(layoutPasses == 1)
        view.layout()
        #expect(layoutPasses == 1)

        // Theme switch invalidates TintKey once.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(tintCalls == 2)
        view.viewDidChangeEffectiveAppearance()
        #expect(tintCalls == 2)

        // Count change reuses cached glyph image and invalidates count measurement.
        view.configure(SidebarPullRequestBadge(count: 4, status: .passing))
        #expect(configureWrites == 2)
        #expect(glyphLookups == 1)
        _ = view.intrinsicContentSize
        #expect(countMeasures == 2)
    }

    @Test func keycapViewCachesConfigureDigitHeightLayoutAndThemeTint() {
        let view = SidebarKeycapView(frame: NSRect(x: 0, y: 0, width: 18, height: 18))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var configureWrites = 0
        var digitMeasures = 0
        var tintCalls = 0
        var layoutPasses = 0
        view.onConfigureWrite = { configureWrites += 1 }
        view.measureDigitHeight = { label in
            digitMeasures += 1
            return label.intrinsicContentSize.height
        }
        view.onTint = { tintCalls += 1 }
        view.onLayoutPass = { layoutPasses += 1 }

        view.isHidden = false
        view.configure(1)
        view.configure(1)
        #expect(configureWrites == 1)

        view.layout()
        view.layout()
        #expect(digitMeasures == 1)
        #expect(layoutPasses == 1)

        view.tint()
        view.tint()
        #expect(tintCalls == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(tintCalls == 2)
        view.viewDidChangeEffectiveAppearance()
        #expect(tintCalls == 2)

        view.configure(2)
        view.layout()
        #expect(configureWrites == 2)
        #expect(digitMeasures == 2)
        #expect(layoutPasses == 2)
    }
}
