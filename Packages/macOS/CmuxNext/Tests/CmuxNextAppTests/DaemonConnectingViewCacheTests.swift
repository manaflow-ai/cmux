import AppKit
import CmuxNextDaemon
@testable import CmuxNextDaemonRecovery
import CmuxNextDesign
import Testing

@MainActor @Suite struct DaemonConnectingViewCacheTests {
    @Test func cachesThemeColorsAndUnavailableContentAcrossRepeatedPasses() {
        _ = NSApplication.shared
        let view = DaemonConnectingView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        var colorApplies = 0
        var contentApplies = 0
        view.onApplyThemeColors = { colorApplies += 1 }
        view.onApplyContent = { contentApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        // First appearance pass applies; repeated appearance/window passes hit cache.
        view.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == 1)
        view.viewDidMoveToWindow()
        view.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == 1)

        // Switching ThemeScope light -> dark invalidates theme color cache once.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == 2)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == 2)

        // Repeated identical startup state skips redundant content writes.
        view.apply(DaemonStartupState.connecting)
        #expect(contentApplies == 0)

        let error = DaemonError.timedOut("session service")
        view.apply(DaemonStartupState.unavailable(error))
        #expect(contentApplies == 1)
        view.apply(DaemonStartupState.unavailable(error))
        #expect(contentApplies == 1)

        // Transition back to connecting invalidates once, then hits cache.
        view.apply(DaemonStartupState.connecting)
        #expect(contentApplies == 2)
        view.apply(DaemonStartupState.connecting)
        #expect(contentApplies == 2)
    }
}
