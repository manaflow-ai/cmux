import Foundation
import Testing
@testable import CmuxMobileModel

/// The one billing gate (``BillingGate``): off for v1, a DEBUG switch to test billing, and release
/// builds that ignore the switch.
@Suite(.serialized) struct BillingGateTests {
    @Test func v1ShipsWithBillingOff() {
        #expect(BillingGate.billingEnabled == false)
        #expect(DevSwitches.named(BillingGate.switchName)?.defaultValue == (BillingGate.billingEnabled ? "on" : "off"))
        #expect(BillingGate.switchKey == "devswitch.billing.enabled")
    }

    @Test func aReleaseBuildIgnoresTheSwitch() {
        for stored in [nil, "on", "off", "junk"] as [String?] {
            #expect(BillingGate.isEnabled(stored: stored, readsDevSwitch: false) == BillingGate.billingEnabled, "\(String(describing: stored))")
        }
    }

    @Test func aDeveloperBuildFollowsTheSwitch() {
        #expect(BillingGate.isEnabled(stored: "on", readsDevSwitch: true))
        #expect(!BillingGate.isEnabled(stored: "off", readsDevSwitch: true))
        #expect(BillingGate.isEnabled(stored: nil, readsDevSwitch: true) == BillingGate.billingEnabled)
        #expect(BillingGate.isEnabled(stored: "maybe", readsDevSwitch: true) == BillingGate.billingEnabled)
    }

    /// Every billing surface reads the model through `offered`: off means none of them gets one.
    @Test func noSurfaceGetsAModelWhileOff() {
        final class Model {}
        let model = Model()
        #expect(BillingGate.offered(model, enabled: false) == nil)
        #expect(BillingGate.offered(model, enabled: true) === model)
        #expect(BillingGate.offered(Model?.none, enabled: true) == nil)
    }

    @Test func theSwitchIsInTheCatalogAndAppliesThroughIt() throws {
        let entry = try #require(DevSwitches.named("billing.enabled"))
        #expect(entry.options.map(\.value).sorted() == ["off", "on"])
        let suite = "cmuxMobile.tests.billinggate.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(DevSwitches.apply(.set(name: "billing.enabled", value: "on"), to: defaults) == .set(name: "billing.enabled", value: "on"))
        #expect(BillingGate.isEnabled(stored: defaults.string(forKey: entry.key), readsDevSwitch: true))
        #expect(DevSwitches.apply(.set(name: "billing.enabled", value: "yes"), to: defaults) == .refused(name: "billing.enabled", value: "yes"))
        DevSwitches.apply(.reset(name: "billing.enabled"), to: defaults)
        #expect(!BillingGate.isEnabled(stored: defaults.string(forKey: entry.key), readsDevSwitch: true))
    }
}
