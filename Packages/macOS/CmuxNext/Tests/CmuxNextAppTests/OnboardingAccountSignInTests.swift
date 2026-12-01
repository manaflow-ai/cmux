@testable import CmuxNextAccounts
@testable import CmuxNextAgentPane
@testable import CmuxNextOnboarding
import CmuxNextPages
import CmuxNextSettings
import Foundation
import os
import Testing

/// The Agents step's in-place sign-in (logins done right): `signInAccounts` and `signInReadiness` in
/// the onboarding state from the daemon, `cmux.onboarding.accounts.run` through Settings > Accounts'
/// own forwarder, and a daemon without `_acpmux/account/readiness` leaving onboarding as before.
@MainActor @Suite(.serialized) struct OnboardingAccountSignInTests {
    @MainActor final class Recorder {
        var opened: [URL] = []
        var readinessReads = 0
    }

    private nonisolated static let accountsReply = Data("""
    {"accounts":[
      {"id":"codex-login","family":"codex","name":"ChatGPT","home":null,"signedIn":false,"enabled":true,
       "builtin":true,"default":true},
      {"id":"github:alex","family":"github","name":"alex","signedIn":true,"default":true,"builtin":false}
    ]}
    """.utf8)

    private nonisolated static let readinessReply = Data("""
    {"providers":[{"family":"github","state":"ready","account":"alex"},
      {"family":"codex","state":"signInRequired","label":"ChatGPT"},{"family":"claude","state":"notInstalled"}]}
    """.utf8)

    private nonisolated static let start = Data("""
    {"account":"codex-login","loginId":"login-9","url":"https://auth.openai.com/codex/device","userCode":"WXYZ-9876",
     "needsCode":false,"expiresAtMs":4102444800000,"added":false}
    """.utf8)

    private func page(_ signIn: OnboardingSignIn?) -> (OnboardingModel, OnboardingPageProvider) {
        let model = OnboardingModel(services: MockOnboardingServices(), step: .agents)
        return (model, OnboardingPageProvider(model: model, signIn: signIn))
    }

    private let scripted = PageCallContext(page: "cmux.onboarding")
    private func clicked(_ event: TimeInterval) -> PageCallContext {
        PageCallContext(page: "cmux.onboarding", userGesture: true, gestureEvent: event)
    }

    @Test func withoutTheForwarderTheOpIsUnknown() async {
        let (_, provider) = page(nil)
        await #expect(throws: PageError.self) {
            _ = try await provider.call("cmux.onboarding.accounts.run", params: ["action": "signInStart"], context: clicked(1))
        }
    }
}
