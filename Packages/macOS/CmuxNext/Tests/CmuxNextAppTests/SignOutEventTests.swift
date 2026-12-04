import CmuxNextCrashReporting
import Foundation
import Sentry
import Testing

/// What a local sign-out sends (I29): how it ended, the coordinator's fixed reason and the bundle id; never a token,
/// an email or an id.
@Suite struct SignOutEventTests {
    @Test func aSessionThatEndedOnItsOwnIsAWarningWithEveryField() {
        let event = SignOutEvent(ending: "session_ended", reason: "forced token refresh failed and no refresh token survives",
                                 bundleID: "com.cmuxterm.app.nightly").event()
        #expect(event.level == .warning)
        #expect(event.fingerprint == ["auth_signed_out", "session_ended"])
        #expect(event.tags == ["event": "auth.signed_out", "ending": "session_ended",
                               "reason": "forced token refresh failed and no refresh token survives",
                               "bundle_id": "com.cmuxterm.app.nightly"])
    }

    @Test func thePersonsOwnSignOutIsInfo() {
        let event = SignOutEvent(ending: "deliberate", reason: "signed out by the person", bundleID: "com.cmuxterm.app").event()
        #expect(event.level == .info)
        #expect(event.tags?["ending"] == "deliberate")
    }

    /// A reason that is not one of the fixed lines (an error text, an email) and an unknown ending are never sent as is.
    @Test func nothingFreeFormLeavesTheMac() {
        let signOut = SignOutEvent(ending: "revoked by a@b.com", reason: "Sign-in failed for a@b.com: token abc.def",
                                   bundleID: "com.cmuxterm.app/../x")
        #expect(signOut.ending == "other")
        #expect(signOut.reason == "unknown")
        #expect(signOut.bundleID == "unknown")
    }
}
