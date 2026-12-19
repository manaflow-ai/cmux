import Foundation
import Testing
@testable import CmuxMobileAgentChat
@testable import CmuxMobileLive

/// Regression coverage for the mobile account picker. The fixtures contain only route metadata,
/// never credentials or customer data.
@MainActor
@Suite struct AccountRoutingLiveTests {
    private func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    @Test func routeListIncludesCustomAccountsAndBuiltinLogin() throws {
        let reply = try json(#"""
        {"family":"claude","active":{"routeId":"claude-work","scope":"chat"},
         "routes":[
           {"id":"claude-work","name":"Work subscription","kind":"direct-subscription","email":"work@example.test","enabled":true,"signedIn":true},
           {"id":"claude-personal","name":"Personal API","kind":"direct-api-key","enabled":true,"signedIn":true}],
         "builtins":{"claude":{"enabled":true,"signedIn":true,"email":"cli@example.test"}}}
        """#)
        let parsed = AcpmuxSessionSource.accountChoices(reply)
        #expect(parsed.family == "claude")
        #expect(parsed.accounts.map(\.id) == ["claude-work", "claude-personal", "claude-login"])
        #expect(parsed.accounts.first?.active == true)
        #expect(parsed.accounts.last?.builtin == true)
        #expect(parsed.accounts.last?.email == "cli@example.test")
    }

    @Test func missingActiveRouteMarksBuiltinDefault() throws {
        let reply = try json(#"{"family":"codex","routes":[{"id":"team","name":"Team","enabled":true}],"builtins":{"codex":{"enabled":true,"signedIn":true}}}"#)
        let parsed = AcpmuxSessionSource.accountChoices(reply)
        #expect(parsed.accounts.first(where: { $0.id == "codex-login" })?.active == true)
        #expect(parsed.accounts.first(where: { $0.id == "team" })?.active == false)
    }

    @Test func anUnavailableAccountStaysVisibleButIsDisabled() throws {
        let reply = try json(#"{"family":"claude","active":{"routeId":"claude-login"},"routes":[{"id":"expired","name":"Expired","enabled":false,"signedIn":false}],"builtins":{"claude":{"enabled":true,"signedIn":true}}}"#)
        let account = try #require(AcpmuxSessionSource.accountChoices(reply).accounts.first(where: { $0.id == "expired" }))
        #expect(account.enabled == false)
        #expect(account.signedIn == false)
    }
}
