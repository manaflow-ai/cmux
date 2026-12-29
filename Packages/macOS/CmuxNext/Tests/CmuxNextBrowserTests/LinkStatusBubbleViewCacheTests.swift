import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Testing

@MainActor
@Suite struct LinkStatusBubbleViewCacheTests {
    @Test func linkStatusBubbleCachesTextColorAcrossLifecyclePassesAndInvalidatesOnAppearanceFlip() {
        _ = NSApplication.shared
        let bubble = LinkStatusBubbleView(frame: NSRect(x: 0, y: 0, width: 240, height: 20))
        bubble.appearance = NSAppearance(named: .aqua)

        var colorApplies = 0
        bubble.onApplyColors = { colorApplies += 1 }

        bubble.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == 1)

        // Repeat appearance/window notifications set needsDisplay and hit text color cache.
        bubble.needsDisplay = false
        bubble.viewDidChangeEffectiveAppearance()
        #expect(bubble.needsDisplay)
        bubble.needsDisplay = false
        bubble.viewDidMoveToWindow()
        #expect(bubble.needsDisplay)
        #expect(colorApplies == 1)

        // Appearance flip invalidates resolved theme color.
        bubble.appearance = NSAppearance(named: .darkAqua)
        bubble.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == 2)
    }
}
