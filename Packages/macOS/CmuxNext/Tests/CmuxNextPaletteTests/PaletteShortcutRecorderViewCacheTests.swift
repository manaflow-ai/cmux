import AppKit
import CmuxNextActions
import CmuxNextDesign
@testable import CmuxNextPalette
import Testing

@MainActor @Suite struct PaletteShortcutRecorderViewCacheTests {
    @Test func cachesStateRowRebuildsLabelMetricsAndThemeColors() {
        let recorder = PaletteShortcutRecorderView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        var heightMeasures = 0
        var sizeMeasures = 0
        var stateUpdates = 0
        var rowRebuilds = 0
        var colorApplies = 0
        recorder.measureLabelHeight = { field in
            heightMeasures += 1
            return PaletteText.height(field)
        }
        recorder.measureLabelSize = { field in
            sizeMeasures += 1
            return CGSize(width: PaletteText.fittingWidth(field), height: PaletteText.height(field))
        }
        recorder.onUpdateState = { stateUpdates += 1 }
        recorder.onRebuildRows = { rowRebuilds += 1 }
        recorder.onApplyColors = { colorApplies += 1 }

        let state = PaletteShortcutRecorderState(actionID: "newTab", actionTitle: "New Tab", currentKeycaps: nil,
                                                 recorded: nil, message: "Press a shortcut", pending: nil, hasDefault: true)
        recorder.update(state)
        #expect(stateUpdates == 1)
        #expect(rowRebuilds == 1)

        recorder.update(state)
        #expect(stateUpdates == 1)
        #expect(rowRebuilds == 1)

        var sameOptions = state
        sameOptions.message = "Try another chord"
        recorder.update(sameOptions)
        #expect(stateUpdates == 2)
        #expect(rowRebuilds == 1)

        recorder.layout()
        #expect(heightMeasures == 2)
        #expect(sizeMeasures == 1)
        recorder.layout()
        #expect(heightMeasures == 2)
        #expect(sizeMeasures == 1)

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(recorder)

        recorder.viewDidChangeEffectiveAppearance()
        let afterLight = colorApplies
        recorder.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        recorder.viewDidChangeEffectiveAppearance()
        #expect(colorApplies > afterLight)
    }
}
