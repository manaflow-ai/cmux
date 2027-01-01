import AppKit
@testable import CmuxNextDesign
import Testing

@Suite("ChromeHover cache")
@MainActor
struct ChromeHoverCacheTests {
    @Test func skipsDuplicateRefreshAndUpdatesOnStateOrThemeSwitch() {
        let light = ThemeInput(
            background: ThemeRGB(hex: 0xF7F7F7),
            foreground: ThemeRGB(hex: 0x111111)
        )
        let dark = ThemeInput(
            background: ThemeRGB(hex: 0x141418),
            foreground: ThemeRGB(hex: 0xF2F2F4)
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 40))
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(host)

        let button = NSView(frame: NSRect(x: 0, y: 0, width: 80, height: 28))
        host.addSubview(button)
        let hover = ChromeHover(button)
        var refreshes = 0
        hover.onRefreshApplied = { refreshes += 1 }

        hover.refresh(animated: false)
        #expect(refreshes == 1)

        hover.refresh(animated: false)
        #expect(refreshes == 1)

        hover.state.pressed = true
        #expect(refreshes == 2)

        hover.refresh(animated: false)
        #expect(refreshes == 2)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        hover.refresh(animated: false)
        #expect(refreshes == 3)

        hover.refresh(animated: false)
        #expect(refreshes == 3)
    }

    @Test func behindContentRefreshClearsExternallyMutatedBackgroundColor() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 40))
        let button = NSView(frame: NSRect(x: 0, y: 0, width: 80, height: 28))
        host.addSubview(button)
        let hover = ChromeHover(button, behindContent: true)
        var refreshes = 0
        hover.onRefreshApplied = { refreshes += 1 }

        hover.refresh(animated: false)
        #expect(refreshes == 1)
        #expect(button.layer?.backgroundColor == nil || button.layer?.backgroundColor?.alpha == 0)

        // Repeated aligned refresh still hits the cache.
        hover.refresh(animated: false)
        #expect(refreshes == 1)

        // Simulate external mutation (e.g. CmuxToastButton resting fill) on shared backing layer.
        button.layer?.backgroundColor = NSColor.systemRed.cgColor
        hover.refresh(animated: false)
        #expect(refreshes == 2)
        #expect(button.layer?.backgroundColor == nil || button.layer?.backgroundColor?.alpha == 0)

        // Subsequent aligned refresh hits the cache again.
        hover.refresh(animated: false)
        #expect(refreshes == 2)
    }
}
