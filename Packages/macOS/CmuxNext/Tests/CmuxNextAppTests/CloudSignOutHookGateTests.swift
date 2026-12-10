@testable import CmuxNextApp
import Testing

/// The cmux account's lifecycle for a new user, as the sign-out hooks see it: first launch signed
/// out, sign in, sign out, sign back in, an expired session, and an offline launch that restores
/// nothing. Every session end runs the hooks exactly once.
@Suite struct CloudSignOutHookGateTests {
    @Test func firstLaunchSignedOutRunsNothing() {
        var gate = CloudSignOutHookGate()
        #expect(gate.observedSignedOut(wasSignedIn: false) == false)
    }

    @Test func explicitSignOutRunsHooksOnceNotTwice() {
        var gate = CloudSignOutHookGate()
        gate.signedIn()
        gate.explicitSignOut()
        #expect(gate.observedSignedOut(wasSignedIn: true) == false)
    }

    @Test func expiredSessionRunsHooksInObserver() {
        var gate = CloudSignOutHookGate()
        gate.signedIn()
        #expect(gate.observedSignedOut(wasSignedIn: true) == true)
    }

    @Test func signOutThenSignBackInThenExpiryStillRunsHooks() {
        var gate = CloudSignOutHookGate()
        gate.signedIn()
        gate.explicitSignOut()
        #expect(gate.observedSignedOut(wasSignedIn: true) == false)
        gate.signedIn()
        #expect(gate.observedSignedOut(wasSignedIn: true) == true)
    }

    @Test func explicitSignOutWithNoLiveSessionLeavesNoStaleFlag() {
        var gate = CloudSignOutHookGate()
        gate.explicitSignOut()
        #expect(gate.observedSignedOut(wasSignedIn: false) == false)
        gate.signedIn()
        #expect(gate.observedSignedOut(wasSignedIn: true) == true)
    }
}
