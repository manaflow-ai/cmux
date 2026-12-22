@testable import CmuxNextActions
import Testing

/// NEXT Cloud's closed gate leaves a paid Classic account only the two actions that run on its Classic machines.
@MainActor @Suite struct ClassicCloudReleaseGateTests {
    @Test(arguments: [false, true]) func classicKeepsOnlyItsTwoActions(classic: Bool) {
        let registry = ActionRegistry.standard()
        registry.addReleaseGates(cloudOpen: { false }, classicCloud: { classic }, pricingOpen: { true })
        for id in ActionRegistry.classicCloudActionIDs { #expect((registry.settingOffReason(for: id) == nil) == classic) }
        #expect(registry.settingOffReason(for: "cloudExec") != nil)
        #expect(registry.settingOffReason(for: "palette.openCloudPane") != nil)
    }
}
