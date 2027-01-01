import AppKit
@testable import CmuxNextSettingsWindow
import Testing

@MainActor @Suite struct DensityOverlayViewCacheTests {
    @Test func renderReusesLiveAttributedTitleAcrossSliderUpdates() {
        let model = DensityOverlayModel()
        let view = DensityOverlayView(model: model, openControls: {})
        let initialTitle = view.live.attributedTitle
        model.opacity = 0.75
        view.render()
        model.zoom = 4
        view.render()
        #expect(view.live.attributedTitle === initialTitle)
    }
}
