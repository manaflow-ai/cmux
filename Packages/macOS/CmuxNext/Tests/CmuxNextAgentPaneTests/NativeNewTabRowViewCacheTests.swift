import AppKit
import CmuxNextDesign
@testable import CmuxNextAgentPane
import Testing

@MainActor @Suite struct NativeNewTabRowViewCacheTests {
    @Test func cachesTextMeasurementsLayoutAndResolvedThemeSelectionTint() {
        let row = NativeNewTabRowView(frame: NSRect(x: 0, y: 0, width: 420, height: NativeNewTabRowView.height))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(row)

        var textMeasures = 0
        var tintUpdates = 0
        var layoutPasses = 0
        row.measureTextWidth = { label in
            textMeasures += 1
            let unbounded = NSRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            return ceil(label.cell?.cellSize(forBounds: unbounded).width ?? label.attributedStringValue.size().width)
        }
        row.onUpdateTint = { tintUpdates += 1 }
        row.onLayoutPass = { layoutPasses += 1 }

        let cache = NSCache<NSString, NSImage>()
        let content = NativeNewTabRowContent(.ask("summarize build"), strings: NativeNewTabStrings())
        row.show(content, selected: true, images: cache)
        #expect(tintUpdates == 1)

        row.layout()
        let afterFirstMeasures = textMeasures
        #expect(afterFirstMeasures == 2) // title + hint (detail is hidden)
        #expect(layoutPasses == 1)

        // Repeat show and layout with identical content, selection, and bounds skip measurements and writes.
        row.show(content, selected: true, images: cache)
        row.layout()
        #expect(tintUpdates == 1)
        #expect(textMeasures == afterFirstMeasures)
        #expect(layoutPasses == 1)

        // Width resize re-runs layout without re-measuring unchanged text strings/fonts.
        row.frame = NSRect(x: 0, y: 0, width: 520, height: NativeNewTabRowView.height)
        row.layout()
        #expect(textMeasures == afterFirstMeasures)
        #expect(layoutPasses == 2)

        // Theme switch invalidates TintKey once while selected.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        row.viewDidChangeEffectiveAppearance()
        #expect(tintUpdates == 2)
        row.viewDidChangeEffectiveAppearance()
        #expect(tintUpdates == 2)

        // Density change invalidates LayoutKey cleanly.
        DensityTokens.$scoped.withValue(DensityPreset.ultraCompact.tokens) {
            row.layout()
        }
        let afterCompact = layoutPasses
        DensityTokens.$scoped.withValue(DensityPreset.spacious.tokens) {
            row.layout()
        }
        #expect(layoutPasses > afterCompact)
    }
}
