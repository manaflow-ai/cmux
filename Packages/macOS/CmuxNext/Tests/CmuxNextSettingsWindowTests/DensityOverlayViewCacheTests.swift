import AppKit
@testable import CmuxNextSettingsWindow
import Testing

@MainActor @Suite struct DensityOverlayViewCacheTests {
    @Test func renderSkipsChromeStyleRewritesAcrossSliderUpdates() {
        let model = DensityOverlayModel()
        let view = DensityOverlayView(model: model, openControls: {})
        #expect(view.chromeApplyCount == 1)
        model.opacity = 0.75
        view.render()
        model.zoom = 4
        view.render()
        #expect(view.chromeApplyCount == 1)
    }
}
