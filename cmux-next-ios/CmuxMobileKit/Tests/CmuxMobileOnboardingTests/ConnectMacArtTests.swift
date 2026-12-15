#if os(iOS)
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileOnboarding

/// Connect your Mac's picture (`devswitch.onboarding.mac-art`): every option the switch offers is a
/// style, a missing or unknown value draws the recommended Mirror, and the ready moment's clock
/// runs from 0 to settled.
@Suite struct ConnectMacArtTests {
    @Test func everySwitchOptionIsAStyle() {
        let options = Set(DevSwitch.onboardingMacArt.options.map(\.value))
        #expect(options == Set(ConnectMacArtStyle.allCases.map(\.rawValue)))
        #expect(DevSwitch.onboardingMacArt.defaultValue == ConnectMacArtStyle.mirror.rawValue)
    }

    @Test func aMissingOrUnknownValueDrawsMirror() throws {
        let defaults = try #require(UserDefaults(suiteName: "ConnectMacArtTests"))
        defaults.removePersistentDomain(forName: "ConnectMacArtTests")
        #expect(ConnectMacArtStyle.current(in: defaults) == .mirror)
        defaults.set("sparkles", forKey: DevSwitch.onboardingMacArt.key)
        #expect(ConnectMacArtStyle.current(in: defaults) == .mirror)
        defaults.set("beacon", forKey: DevSwitch.onboardingMacArt.key)
        #expect(ConnectMacArtStyle.current(in: defaults) == .beacon)
    }

    @Test func theReadyClock() {
        let waiting = ArtClock(t: 3, r: nil, still: false)
        #expect(!waiting.isReady)
        #expect(waiting.ready(0, 1) == 0)
        let moment = ArtClock(t: 3, r: 0.5, still: false)
        #expect(moment.ready(0, 1) == 0.5)
        let settled = ArtClock(t: 0, r: .infinity, still: true)
        #expect(settled.ready(0.2, 0.4) == 1)
        #expect(ConnectMacArtStyle.allCases.allSatisfy { $0.readyDuration > 0 && $0.readyDuration < 3 })
    }
}
#endif
