import AppKit
@testable import CmuxNextRemoteView
import Testing

@MainActor @Suite struct RemoteUpstreamIndicatorCacheTests {
    @Test func skipsRedundantRebuildsAndIgnoresUnrenderedColorFields() {
        let indicator = RemoteUpstreamIndicator(frame: NSRect(x: 0, y: 0, width: 160, height: RemoteUpstreamIndicator.height))
        var rebuilds = 0
        indicator.onUpdateRebuild = { rebuilds += 1 }

        var colors = RemotePaneColors()
        colors.separator = NSColor(srgbRed: 0.2, green: 0.2, blue: 0.2, alpha: 0.2)
        colors.accent = NSColor(srgbRed: 0.1, green: 0.5, blue: 0.95, alpha: 1)
        colors.textPrimary = NSColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1)
        colors.hoverFill = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.06)

        indicator.update(kinds: [.microphone], colors: colors)
        indicator.update(kinds: [.microphone], colors: colors)
        #expect(rebuilds == 1)
        #expect(!indicator.isHidden)

        // Changing a color field not drawn by the indicator does not rebuild the row.
        var unrelated = colors
        unrelated.background = NSColor(srgbRed: 0.3, green: 0.4, blue: 0.5, alpha: 1)
        indicator.update(kinds: [.microphone], colors: unrelated)
        #expect(rebuilds == 1)

        // Changing a rendered color rebuilds once.
        var darkColors = colors
        darkColors.textPrimary = NSColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1)
        indicator.update(kinds: [.microphone], colors: darkColors)
        indicator.update(kinds: [.microphone], colors: darkColors)
        #expect(rebuilds == 2)

        // Changing active kinds rebuilds once.
        indicator.update(kinds: [.microphone, .screen], colors: darkColors)
        #expect(rebuilds == 3)
    }
}
