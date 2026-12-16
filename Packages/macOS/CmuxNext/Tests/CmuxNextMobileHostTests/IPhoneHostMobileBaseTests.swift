import Foundation
@testable import CmuxNextMobileHost
import Testing

/// A Debug launch's `CMUX_NEXT_MOBILE_API_URL` reaches the mobile service even though every launch carries a
/// runtime selection: before, the selection's origin came first and the override never took effect.
@Suite struct IPhoneHostMobileBaseTests {
    static let local = URL(string: "http://127.0.0.1:8799")!
    static let selected = URL(string: "https://mobile.example.test")!

    @Test func theLaunchOverrideBeatsTheSelectedBackend() {
        #expect(IPhoneHostService.mobileBase(override: Self.local, selected: Self.selected, production: false) == Self.local)
    }

    @Test func withoutAnOverrideTheSelectedBackendAnswers() {
        #expect(IPhoneHostService.mobileBase(override: nil, selected: Self.selected, production: true) == Self.selected)
    }

    @Test func withNeitherTheSignInPicksTheDefault() {
        #expect(IPhoneHostService.mobileBase(override: nil, selected: nil, production: true) == IPhoneHostService.productionAPI)
        #expect(IPhoneHostService.mobileBase(override: nil, selected: nil, production: false) == IPhoneHostService.developmentAPI)
    }
}
