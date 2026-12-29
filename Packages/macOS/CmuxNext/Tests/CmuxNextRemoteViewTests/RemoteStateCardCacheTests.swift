import AppKit
@testable import CmuxNextRemoteView
import Testing

@MainActor @Suite struct RemoteStateCardCacheTests {
    @Test func skipsRedundantConfigureRebuildsAndInvalidatesOnOverlayHostOrColorChange() {
        let card = RemoteStateCard(frame: NSRect(x: 0, y: 0, width: 380, height: 180))
        var rebuilds = 0
        card.onConfigureRebuild = { rebuilds += 1 }

        var lightColors = RemotePaneColors()
        lightColors.textPrimary = NSColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1)
        lightColors.textSecondary = NSColor(srgbRed: 0.4, green: 0.4, blue: 0.4, alpha: 1)
        lightColors.attention = NSColor(srgbRed: 0.9, green: 0.6, blue: 0.1, alpha: 1)
        lightColors.selectionFill = NSColor(srgbRed: 0.2, green: 0.4, blue: 0.9, alpha: 0.2)
        lightColors.hoverFill = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.06)

        var darkColors = lightColors
        darkColors.textPrimary = NSColor(srgbRed: 0.92, green: 0.92, blue: 0.92, alpha: 1)
        darkColors.textSecondary = NSColor(srgbRed: 0.65, green: 0.65, blue: 0.65, alpha: 1)

        card.configure(overlay: .waitingForConsent, host: "mac-studio", colors: lightColors)
        card.configure(overlay: .waitingForConsent, host: "mac-studio", colors: lightColors)
        #expect(rebuilds == 1)

        // Changing host rebuilds once.
        card.configure(overlay: .waitingForConsent, host: "mac-mini", colors: lightColors)
        card.configure(overlay: .waitingForConsent, host: "mac-mini", colors: lightColors)
        #expect(rebuilds == 2)

        // Theme color change rebuilds once.
        card.configure(overlay: .waitingForConsent, host: "mac-mini", colors: darkColors)
        card.configure(overlay: .waitingForConsent, host: "mac-mini", colors: darkColors)
        #expect(rebuilds == 3)

        // Switching overlay state rebuilds once.
        card.configure(overlay: .ended(.hostStoppedSharing), host: "mac-mini", colors: darkColors)
        card.configure(overlay: .ended(.hostStoppedSharing), host: "mac-mini", colors: darkColors)
        #expect(rebuilds == 4)
    }
}
