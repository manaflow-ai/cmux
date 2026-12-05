#if os(iOS)
@testable import CmuxMobileAuth
import CMUXAuthCore
import Testing

/// Delete Account asks the mobile service to forget the account's devices first, except in a build whose
/// cloud calls are refused: the fleet's untagged Debug UI-test build failed every deletion there with
/// "Couldn't remove your devices" (AccountDeletionLiveUITests, 2026-12-04), though it never reached the service.
@Suite struct AccountDeletionPurgeTests {
    @Test func shippingAndTaggedBuildsPurge() {
        #expect(CmuxMobileAuthModel.purgesServiceData(buildSpace: .nightly))
        #expect(CmuxMobileAuthModel.purgesServiceData(buildSpace: CMUXBuildSpaceState(devBuild: true, devTag: "feat-x")))
    }

    @Test func aRefusedBuildSkipsThePurge() {
        #expect(!CmuxMobileAuthModel.purgesServiceData(buildSpace: CMUXBuildSpaceState(devBuild: true, devTag: nil)))
        #expect(!CmuxMobileAuthModel.purgesServiceData(buildSpace: .misconfiguredDev(reason: "it has no tag")))
    }
}
#endif
