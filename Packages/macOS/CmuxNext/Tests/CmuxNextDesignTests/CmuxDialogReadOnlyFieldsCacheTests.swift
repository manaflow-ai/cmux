import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct CmuxDialogReadOnlyFieldsCacheTests {
    @Test func codeWellCachesPaintAndInvalidatesOnThemeChange() {
        _ = NSApplication.shared
        let well = CmuxDialogCodeWell(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        var paints = 0
        well.onPaint = { paints += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(well)

        well.viewDidChangeEffectiveAppearance()
        #expect(paints == 1)
        well.viewDidMoveToWindow()
        well.viewDidChangeBackingProperties()
        well.viewDidChangeEffectiveAppearance()
        #expect(paints == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        well.viewDidChangeEffectiveAppearance()
        #expect(paints == 2)
        well.viewDidChangeEffectiveAppearance()
        #expect(paints == 2)
    }

    @Test func countdownSkipsDuplicateTicksAndOnlyReassignsThemeColorOnUrgencyFlip() {
        _ = NSApplication.shared
        let label = ThemedLabel(labelWithString: "")
        let until = Date(timeIntervalSinceReferenceDate: 1_000)
        let countdown = CmuxDialogCountdownView(label, until: until, format: "Expires in %@")
        var current = Date(timeIntervalSinceReferenceDate: 800)
        countdown.now = { current }
        var ticks = 0
        var urgencyApplies = 0
        countdown.onApplyTick = { ticks += 1 }
        countdown.onApplyUrgency = { urgencyApplies += 1 }

        // First controlled tick updates text and urgency once; duplicate timestamp hits cache.
        countdown.draw()
        let baselineTicks = ticks
        let baselineUrgency = urgencyApplies
        countdown.draw()
        #expect(ticks == baselineTicks)
        #expect(urgencyApplies == baselineUrgency)

        // Advancing 1 second while still non-urgent updates text without reassigning themeColor.
        current = Date(timeIntervalSinceReferenceDate: 801)
        countdown.draw()
        #expect(ticks == baselineTicks + 1)
        #expect(urgencyApplies == baselineUrgency)

        // Crossing into the last minute updates both text and urgent danger themeColor once.
        current = Date(timeIntervalSinceReferenceDate: 950)
        countdown.draw()
        #expect(ticks == baselineTicks + 2)
        #expect(urgencyApplies == baselineUrgency + 1)

        // Advancing another second within the last minute does not reassign themeColor again.
        current = Date(timeIntervalSinceReferenceDate: 951)
        countdown.draw()
        #expect(ticks == baselineTicks + 3)
        #expect(urgencyApplies == baselineUrgency + 1)
    }
}
