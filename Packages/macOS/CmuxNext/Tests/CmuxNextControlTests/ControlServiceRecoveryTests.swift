import Testing
@testable import CmuxNextControl

/// An older app can keep the channel's control socket after Sparkle has
/// installed a newer bundle. The newer process must reclaim that UI owner so
/// its router registers the daemon-backed sync barrier.
@Suite struct ControlServiceRecoveryTests {
    @Test func aDifferentBundleOwnerIsRecoverable() {
        #expect(ControlService.shouldRecoverOwner(
            peerBundlePath: "/Applications/cmux NEXT.app",
            peerBuild: "100",
            currentBundlePath: "/Applications/cmux NIGHTLY.app",
            currentBuild: "200"))
    }

    @Test func theCurrentBuildOwnerIsNeverTerminated() {
        #expect(!ControlService.shouldRecoverOwner(
            peerBundlePath: "/Applications/cmux NIGHTLY.app",
            peerBuild: "200",
            currentBundlePath: "/Applications/cmux NIGHTLY.app",
            currentBuild: "200"))
    }

    @Test func anUnverifiableOwnerIsLeftAlone() {
        #expect(!ControlService.shouldRecoverOwner(
            peerBundlePath: nil,
            peerBuild: nil,
            currentBundlePath: "/Applications/cmux NIGHTLY.app",
            currentBuild: "200"))
    }
}
