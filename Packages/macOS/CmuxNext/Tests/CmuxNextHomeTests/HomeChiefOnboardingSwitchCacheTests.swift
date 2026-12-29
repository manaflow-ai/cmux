import AppKit
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeChiefOnboardingSwitchCacheTests {
    @Test func switchCachesKnobShadowSideAcrossTogglesAndLayouts() throws {
        let toggle = HomeChiefOnboardingSwitch(frame: NSRect(origin: .zero, size: HomeChiefOnboardingSwitch.size))
        toggle.layoutSubtreeIfNeeded()
        let firstSide = try #require(toggle.cachedKnobShadowSide)
        #expect(firstSide == HomeChiefOnboardingSwitch.knobSide)

        toggle.isOn = true
        toggle.layoutSubtreeIfNeeded()
        #expect(toggle.cachedKnobShadowSide == firstSide)

        toggle.applyScale(1.25)
        toggle.layoutSubtreeIfNeeded()
        #expect(toggle.cachedKnobShadowSide == HomeChiefOnboardingSwitch.knobSide * 1.25)
    }
}
