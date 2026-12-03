import Testing
@testable import CmuxDomain

@Suite struct SessionStateTests {
    @Test func accountIsOnlyThereWhenSignedIn() {
        let account = Account(id: "u1", displayName: "Ada")
        #expect(SessionState.restoring.account == nil)
        #expect(SessionState.signedOut.account == nil)
        #expect(SessionState.signedIn(account).account == account)
    }

    @Test func aMacIsOnlineUnlessItsLinkIsOffline() {
        #expect(!MacLink.offline.isOnline)
        #expect(MacLink.connecting.isOnline && !MacLink.connecting.isConnected)
        #expect(MacLink.waitingForApproval.isOnline)
        #expect(MacLink.trouble("x").isOnline)
        #expect(MacLink.connected.isConnected)
    }
}
