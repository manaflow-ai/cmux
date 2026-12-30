import AppKit
@testable import CmuxNextOnboarding
import Testing

@MainActor @Suite struct SplashStudioBackdropNSViewCacheTests {
    @Test func cachesGradientUpdatesAcrossSteadyLayoutAndWinRectCalls() {
        let initialWin = CGRect(x: 120, y: 80, width: 960, height: 640)
        let backdrop = SplashStudioBackdropNSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), winRectCSS: initialWin)
        var gradientUpdates = 0
        backdrop.onUpdateGradients = { gradientUpdates += 1 }

        // Init already laid out gradients for (1200x800, initialWin).
        backdrop.layout()
        backdrop.updateWinRectCSS(initialWin)
        #expect(gradientUpdates == 0)

        // Updating winRectCSS invalidates GradientKey once.
        let movedWin = CGRect(x: 140, y: 90, width: 960, height: 640)
        backdrop.updateWinRectCSS(movedWin)
        backdrop.updateWinRectCSS(movedWin)
        backdrop.layout()
        #expect(gradientUpdates == 1)

        // Resizing bounds invalidates GradientKey once.
        backdrop.frame = NSRect(x: 0, y: 0, width: 1440, height: 900)
        backdrop.layout()
        backdrop.layout()
        #expect(gradientUpdates == 2)
    }
}
