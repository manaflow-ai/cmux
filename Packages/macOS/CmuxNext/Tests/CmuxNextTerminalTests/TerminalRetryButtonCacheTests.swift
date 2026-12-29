import AppKit
import CmuxNextDesign
@testable import CmuxNextTerminal
import Testing

@MainActor
@Suite struct TerminalRetryButtonCacheTests {
    @Test func retryButtonCachesThemeTintAndInvalidatesOnAppearanceAndExternalOverride() {
        _ = NSApplication.shared
        let button = TerminalRetryButton()
        button.appearance = NSAppearance(named: .aqua)

        var tintApplies = 0
        button.onApplyThemeTint = { tintApplies += 1 }

        button.viewDidChangeEffectiveAppearance()
        #expect(tintApplies == 1)

        // Repeat appearance/window notifications set needsDisplay and hit tint cache.
        button.needsDisplay = false
        button.viewDidChangeEffectiveAppearance()
        #expect(button.needsDisplay)
        button.needsDisplay = false
        button.viewDidMoveToWindow()
        #expect(button.needsDisplay)
        #expect(tintApplies == 1)

        // Appearance flip invalidates cached tint & bezel colors.
        button.appearance = NSAppearance(named: .darkAqua)
        button.viewDidChangeEffectiveAppearance()
        #expect(tintApplies == 2)

        // Direct external contentTintColor / bezelColor override invalidates cache.
        button.contentTintColor = .systemRed
        button.viewDidChangeEffectiveAppearance()
        #expect(tintApplies == 3)
        #expect(button.contentTintColor != .systemRed)

        button.bezelColor = .systemGreen
        button.viewDidChangeEffectiveAppearance()
        #expect(tintApplies == 4)
        #expect(button.bezelColor != .systemGreen)
    }
}
