import Foundation
import Testing
@testable import CmuxMobileAgentChat
import CmuxMobileTransport
@testable import CmuxMobileLive

/// Regression coverage for the mobile account picker. The fixtures contain only route metadata,
/// never credentials or customer data.
@MainActor
@Suite struct AccountRoutingLiveTests {
    private func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    private final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var _active: String?
        private var _picks: [String?] = []
        init(active: String? = nil) { _active = active }
        var active: String? { lock.withLock { _active } }
        var picks: [String?] { lock.withLock { _picks } }
        func picked(_ id: String?) { lock.withLock { _picks.append(id); _active = id } }
    }

    private static func reply(_ id: String, _ result: String) -> Data {
        Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8)
    }

    private static func link(_ mac: Mac) -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            switch method {
            case "initialize":
                return [reply(id, #"{"protocolVersion":1,"_meta":{"acpmux":{"capabilities":["acpmux-v1"]}}}"#)]
            case "_acpmux/watch":
                return [reply(id, #"{"sessions":[{"sessionId":"s1","name":"Accounts","harness":"claude","cwd":"/tmp/w","status":"idle"}]}"#)]
            case "_acpmux/attach":
                return [reply(id, #"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":false,"lastSeq":0,"events":[]}"#)]
            case "_acpmux/route/list":
                let active = mac.active.map { #"{"routeId":"#($0)","scope":"chat"}"# } ?? "null"
                return [reply(id, #"{"family":"claude","active":#(active),"routes":[{"id":"claude-work","name":"Work","kind":"direct-subscription","email":"work@example.test","enabled":true,"signedIn":true},{"id":"codex-only","name":"Codex only","kind":"direct-api-key","families":["codex"],"enabled":true,"signedIn":true,"serves":false}],"builtins":{"claude":{"enabled":true,"signedIn":true,"email":"cli@example.test"}}}"#)]
            case "_acpmux/chat/route.set":
                let params = object["params"] as? [String: Any]
                let route = params?["routeId"] as? String
                if route == "refused" {
                    return [Data(#"{"jsonrpc":"2.0","id":#(id),"error":{"code":-32602,"message":"route refused","data":{"reason":"route.invalid"}}}"#.utf8)]
                }
                mac.picked(route)
                let routeJSON = route.map { "\"\($0)\"" } ?? "null"
                return [reply(id, #"{"routeId":#(routeJSON),"applied":"now"}"#)]
            default:
                return [reply(id, "{}")]
            }
        }
    }

    private static let summary = AgentSessionSummary(id: "s1", name: "Accounts", harness: "claude",
                                                      agentName: "Claude", cwd: "/tmp/w", workspaceTitle: "w", macName: "mini")

    private func settle(_ until: () -> Bool) async {
        for _ in 0..<2000 where !until() { await Task.yield() }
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

    @Test func aSignedOutAccountStaysVisibleButIsDisabled() throws {
        let reply = try json(#"{"family":"claude","active":{"routeId":"claude-login"},"routes":[{"id":"expired","name":"Expired","enabled":true,"signedIn":false}],"builtins":{"claude":{"enabled":true,"signedIn":true}}}"#)
        let account = try #require(AcpmuxSessionSource.accountChoices(reply).accounts.first(where: { $0.id == "expired" }))
        #expect(account.enabled == true)
        #expect(account.signedIn == false)
    }

    @Test func aDisabledActiveAccountRemainsVisible() throws {
        let reply = try json(#"{"family":"claude","active":{"routeId":"expired"},"routes":[{"id":"expired","name":"Expired","enabled":false,"signedIn":false}],"builtins":{"claude":{"enabled":true,"signedIn":true}}}"#)
        let account = try #require(AcpmuxSessionSource.accountChoices(reply).accounts.first(where: { $0.id == "expired" }))
        #expect(account.enabled == false)
        #expect(account.active)
    }

    @Test func livePickerRoutesSelectionsAndRefusalsThroughTheMac() async throws {
        let mac = Mac()
        let link = Self.link(mac)
        let hub = AcpmuxHub()
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        let store = AgentChatStore(source: hub.source(sessionID: "s1", summary: Self.summary))
        defer { withExtendedLifetime(hub) {} }

        await settle { store.accounts.count == 2 }
        #expect(store.accounts.map(\.id) == ["claude-work", "claude-login"])
        #expect(store.accounts.first(where: { $0.id == "claude-login" })?.active == true)

        store.setAccount("claude-work")
        await settle { mac.picks == ["claude-work"] }
        #expect(mac.picks == ["claude-work"])

        store.setAccount(nil)
        await settle { mac.picks.count == 2 }
        #expect(mac.picks == ["claude-work", nil])

        store.setAccount("refused")
        await settle { !hub.refusedPicks.isEmpty }
        #expect(hub.refusedPicks.last?.messages.first?.contains("route refused") == true)
    }
}
