import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor
@Suite struct PaletteScopeChipViewsCacheTests {
    @Test func scopeChipAndKeywordHintCacheMeasurementsAndStyleAcrossRepeatLayoutPasses() {
        _ = NSApplication.shared
        let chip = PaletteScopeChip(levelIndex: 1, scope: .scopes, title: "Scopes", symbol: "square.grid.2x2")
        let view = PaletteScopeChipView(chip: chip, style: .token, isTop: true)
        view.appearance = NSAppearance(named: .aqua)

        var textMeasures = 0
        view.measureText = { label in
            textMeasures += 1
            return (PaletteText.fittingWidth(label), PaletteText.height(label))
        }
        var styleApplies = 0
        view.onApplyStyle = { styleApplies += 1 }

        // preferredHeight, fittingWidth, and layout share one cached text measurement.
        let h = view.preferredHeight
        let w = view.fittingWidth
        view.frame = NSRect(x: 0, y: 0, width: w, height: h)
        view.layout()
        view.layout()
        #expect(textMeasures == 1)
        #expect(styleApplies == 1)

        // Appearance flip marks needsLayout & needsDisplay and invalidates style cache.
        view.appearance = NSAppearance(named: .darkAqua)
        view.needsDisplay = false
        view.needsLayout = false
        view.viewDidChangeEffectiveAppearance()
        #expect(view.needsLayout)
        #expect(view.needsDisplay)
        view.layout()
        #expect(styleApplies == 2)

        // PaletteKeywordHintView skips repeat update(title:) and shares cached hint metrics across fittingWidth & layout.
        let hint = PaletteKeywordHintView(frame: NSRect(x: 0, y: 0, width: 180, height: 24))
        var hintMeasures = 0
        hint.measureHint = { label in
            hintMeasures += 1
            return (PaletteText.fittingWidth(label), PaletteText.height(label), PaletteText.textInset(label))
        }

        hint.update(title: "Tabs")
        _ = hint.fittingWidth
        hint.layout()
        #expect(hintMeasures == 1)

        hint.needsLayout = false
        hint.update(title: "Tabs")
        #expect(!hint.needsLayout)
        _ = hint.fittingWidth
        #expect(hintMeasures == 1)

        hint.update(title: "Workspaces")
        _ = hint.fittingWidth
        #expect(hintMeasures == 2)
    }
}
