import CmuxNextRemote
import Testing

struct RemoteRelayProjectSourceTests {
    @Test(arguments: ["repo.clone", "github.repos.checkout"])
    func localCheckoutStaysOffTheRelayAllowlist(method: String) {
        let policy = RemoteRelayPolicy(allowed: [method])
        #expect(policy.decide(method: method, params: [:], owned: .init()) == .deny(.notAllowlisted(method)))
    }

    /// Opening an any-content pane starts a native helper program on this Mac: no relay may ever allow it.
    @Test func anyContentPaneOpenStaysOffTheRelayAllowlist() {
        let policy = RemoteRelayPolicy(allowed: ["remoteLayer.open"])
        #expect(policy.decide(method: "remoteLayer.open", params: [:], owned: .init()) == .deny(.notAllowlisted("remoteLayer.open")))
    }
}
