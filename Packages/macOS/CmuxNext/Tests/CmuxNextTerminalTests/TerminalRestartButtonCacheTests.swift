import AppKit
import CmuxNextDesign
@testable import CmuxNextTerminal
import Testing

@MainActor @Suite struct TerminalRestartButtonCacheTests {
    @Test func cachesThemeTintAndSkipsRedundantStatusTransitions() {
        let button = TerminalRestartButton()
        button.onRestart = {}
        var tintApplies = 0
        var titleApplies = 0
        button.onApplyThemeTint = { tintApplies += 1 }
        button.onApplyTitle = { titleApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(button)

        button.applyThemeTint()
        let afterLight = tintApplies
        button.applyThemeTint()
        #expect(tintApplies == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        button.applyThemeTint()
        #expect(tintApplies == afterLight + 1)
        button.applyThemeTint()
        #expect(tintApplies == afterLight + 1)

        // Status transitions update title only when the effective button mode changes.
        button.show(.connected, stall: .linkLost)
        let afterLinkLost = titleApplies
        #expect(afterLinkLost == 1)
        #expect(!button.isHidden)

        button.show(.connected, stall: .linkLost)
        #expect(titleApplies == afterLinkLost)

        button.show(.exited)
        #expect(titleApplies == afterLinkLost + 1)
        button.show(.exited)
        #expect(titleApplies == afterLinkLost + 1)
    }
}
