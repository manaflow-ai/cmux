import AppKit
import CmuxNextDesign
@testable import CmuxNextHomeEngine
import CmuxNextHomeModel
import Testing

@MainActor @Suite struct HomeChiefComputerControlBarCacheTests {
    @Test func cachesThemeFillAndControlRedrawAcrossRepeatedUpdatesAndThemeChanges() {
        let bar = HomeChiefComputerControlBar()
        var fillApplies = 0
        var redrawApplies = 0
        bar.onApplyFill = { fillApplies += 1 }
        bar.onRedrawControls = { redrawApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(bar)

        bar.viewDidChangeEffectiveAppearance()
        #expect(fillApplies == 1)

        bar.viewDidChangeEffectiveAppearance()
        bar.viewDidMoveToWindow()
        #expect(fillApplies == 1)

        // Light -> dark invalidates resolved fill/border colors.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        bar.viewDidChangeEffectiveAppearance()
        #expect(fillApplies == 2)

        bar.viewDidChangeEffectiveAppearance()
        #expect(fillApplies == 2)

        // Redraw caches control updates when lease state and failure flag are unchanged.
        bar.chief = { "mario" }
        bar.source = HomeChiefComputerControlSource(
            state: { .init(holder: .human) },
            observe: { _ in NSObject() },
            takeOver: {},
            handBack: {}
        )
        let afterAttach = redrawApplies
        #expect(afterAttach == 1)

        bar.redraw()
        bar.redraw()
        #expect(redrawApplies == afterAttach)

        bar.sendFailed()
        #expect(redrawApplies == afterAttach + 1)

        bar.sendFailed()
        #expect(redrawApplies == afterAttach + 1)
    }
}
