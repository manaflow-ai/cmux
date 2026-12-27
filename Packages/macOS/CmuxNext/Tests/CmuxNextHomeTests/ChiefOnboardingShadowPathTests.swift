import AppKit
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct ChiefOnboardingShadowPathTests {
    @Test func segmentButtonSetsAndClearsShadowPathWithSelection() throws {
        let button = HomeChiefOnboardingButton(style: .segment, title: "Compact")
        button.frame = NSRect(x: 0, y: 0, width: 96, height: 23)
        button.layoutSubtreeIfNeeded()
        #expect(button.layer?.shadowOpacity == 0)
        #expect(button.layer?.shadowPath == nil)

        button.isOn = true
        button.layoutSubtreeIfNeeded()
        let layer = try #require(button.layer)
        #expect(layer.shadowOpacity > 0)
        let path = try #require(layer.shadowPath)
        #expect(path.boundingBoxOfPath == button.bounds)

        button.isOn = false
        #expect(layer.shadowOpacity == 0)
        #expect(layer.shadowPath == nil)
    }

    @Test func onboardingSwitchKnobSetsShadowPath() throws {
        let toggle = HomeChiefOnboardingSwitch(frame: NSRect(origin: .zero, size: HomeChiefOnboardingSwitch.size))
        toggle.layoutSubtreeIfNeeded()
        let knob = try #require(toggle.layer?.sublayers?.first(where: { $0.shadowOpacity > 0 }))
        let path = try #require(knob.shadowPath)
        #expect(path.boundingBoxOfPath == knob.bounds)
    }
}
