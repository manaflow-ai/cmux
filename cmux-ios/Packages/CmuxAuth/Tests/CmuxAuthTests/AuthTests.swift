import CmuxCore
import Foundation
import Testing
@testable import CmuxAuth

@Suite struct AuthTests {
    @Test func environmentByName() {
        #expect(AuthEnvironment.named("development") == .development)
        #expect(AuthEnvironment.named(nil) == .production)
        #expect(AuthEnvironment.named("anything") == .production)
        #expect(AuthEnvironment.production.publishableClientKey.isEmpty)
    }

    @Test func codeIsLowercasedBeforeTheNonce() {
        #expect(SessionClient.composedCode("AB12CD", nonce: "xyz") == "ab12cdxyz")
    }

    @Test func nameFallsBackToTheAddress() {
        #expect(SessionClient.name(fromEmail: "aziz@example.com") == "aziz")
    }

    @Test func serviceCodesBecomeSentences() {
        #expect(SignInError.message(forCode: "verification_code_expired", fallback: "x").contains("expired"))
        #expect(SignInError.message(forCode: "SOMETHING_NEW", fallback: "Server said no") == "Server said no")
        #expect(SignInError.message(forCode: "SOMETHING_NEW", fallback: "") == "Sign-in failed (SOMETHING_NEW).")
    }

    @Test func rememberedAccountRoundTrips() {
        let suite = "cmux.auth.tests.\(UUID().uuidString)"
        let store = RememberedAccount(key: "account", defaults: { UserDefaults(suiteName: suite)! })
        #expect(store.load() == nil)
        store.save(Account(id: "1", name: "Aziz", email: "a@b.c"))
        #expect(store.load() == Account(id: "1", name: "Aziz", email: "a@b.c"))
        store.clear()
        #expect(store.load() == nil)
        UserDefaults().removePersistentDomain(forName: suite)
    }
}
