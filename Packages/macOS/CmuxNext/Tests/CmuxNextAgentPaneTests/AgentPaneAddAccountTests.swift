import Foundation
import Testing
@testable import CmuxNextAgentPane

private actor AccountNoHost: AgentPaneHostProviding {
    func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
}

/// The Keychain in memory: what was stored under which reference, and what was taken back out.
private final class MemoryKeys: ClaudeTokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var _stored: [String: String] = [:]
    private var _deleted: [String] = []
    var stored: [String: String] { lock.withLock { _stored } }
    var deleted: [String] { lock.withLock { _deleted } }
    func store(_ key: String, socket: String) async throws -> String {
        lock.withLock {
            let reference = "keychain:test/claude-token-\(_stored.count + 1)"
            _stored[reference] = key
            return reference
        }
    }
    func delete(_ reference: String, socket: String) async { lock.withLock { _deleted.append(reference) } }
}

@Suite(.serialized)
@MainActor
struct AgentPaneAddAccountTests {
    private let params: [String: String] = ["id": "work", "kind": "direct-subscription", "family": "claude", "name": "Work login", "accountHome": "/tmp/account-work"]

    @Test func decodesTypedRequestWithoutLoggingAccountDetails() {
        let request = AgentPaneRequest(body: ["method": "account.add", "params": params])
        #expect(request.description == "addAccount")
        #expect(!String(reflecting: request).contains("account-work"))
        #expect(AgentPaneRequest(body: ["method": "account.add", "params": params.merging(["replace": "true"]) { _, value in value }]).description == "unsupported")
        #expect(AgentPaneRequest(body: ["method": "account.add", "params": ["id": "work", "kind": 1]]).description == "unsupported")
        #expect(AgentPaneRequest(body: ["method": "account.add", "params": params.filter { $0.key != "family" }]).description == "unsupported")
    }

    @Test(arguments: ["claude", "codex"])
    func onlyOneRealGestureForwardsTheTypedAddThroughTheLocalSocket(family: String) async throws {
        let params = self.params.merging(["family": family]) { _, value in value }
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("a-\(UUID().uuidString).sock").path
        let relay = try OneShotRelay(path: socket, replies: [
            #"{"jsonrpc":"2.0","id":1,"result":{"_meta":{"acpmux":{"origin":"local"}}}}"#,
            #"{"jsonrpc":"2.0","id":2,"result":{"id":"work","kind":"direct-subscription","name":"Work login"}}"#,
        ])
        defer { relay.stop() }
        let model = AgentPaneModel(host: AccountNoHost(), sessionId: "session-1")
        model.transport.acpmuxSocket = socket
        let request = AgentPaneRequest(body: ["method": "account.add", "params": params])
        let refused = await model.respond(to: request)
        #expect((refused["error"] as? [String: Any])?["code"] as? String == "transport.gesture_required")
        #expect(relay.requests.isEmpty)
        model.transport.gestures.record(click: true)
        let added = await model.respond(to: request)
        #expect((added["value"] as? [String: Any])?["id"] as? String == "work")
        let calls = relay.requests.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        let add = try #require(calls.first { $0["method"] as? String == "_acpmux/route/add" })
        let forwarded = try #require(add["params"] as? [String: Any])
        #expect(forwarded["families"] as? [String] == [family])
        #expect(forwarded["family"] == nil)
        for (key, value) in params where key != "family" { #expect(forwarded[key] as? String == value) }
        #expect(!model.transport.gestures.isAvailable)
        let replayed = await model.respond(to: request)
        #expect((replayed["error"] as? [String: Any])?["code"] as? String == "transport.gesture_required")
    }

    @Test func expandsOnlyAHomeRelativeAccountFolder() {
        #expect(AgentPaneAddAccount.expandedHome("~/.cmux/accounts/chatgpt-2", homeDirectory: "/Users/x")
            == ["accountHome": "/Users/x/.cmux/accounts/chatgpt-2"])
        #expect(AgentPaneAddAccount.expandedHome("/tmp/account-work", homeDirectory: "/Users/x").isEmpty)
        #expect(AgentPaneAddAccount.expandedHome("~/", homeDirectory: "/Users/x").isEmpty)
        #expect(AgentPaneAddAccount.expandedHome("~other/x", homeDirectory: "/Users/x").isEmpty)
        #expect(AgentPaneAddAccount.expandedHome(nil).isEmpty)
        let request = AgentPaneAddAccount(params: params.merging(["accountHome": "~/.cmux/accounts/work"]) { _, value in value })
        #expect(request?.fields["accountHome"] == (NSHomeDirectory() as NSString).appendingPathComponent(".cmux/accounts/work"))
    }

    @Test func aShadowLoginIsAFlagAndNothingElse() {
        let shadow = AgentPaneAddAccount(params: (params as [String: Any]).merging(["shadow": true]) { _, value in value })
        #expect(shadow?.shadow == true)
        #expect(shadow?.fields["shadow"] == nil)
        #expect(AgentPaneAddAccount(params: params)?.shadow == false)
        #expect(AgentPaneAddAccount(params: (params as [String: Any]).merging(["shadow": "yes"]) { _, value in value }) == nil)

        // Remote peer sessionId is accepted only for direct-subscription (with ~/ left for the peer to expand).
        let remoteSub = AgentPaneAddAccount(params: [
            "id": "claude-2", "kind": "direct-subscription", "family": "claude",
            "accountHome": "~/.cmux/accounts/claude-2", "sessionId": "leo-home/s1",
        ])
        #expect(remoteSub?.sessionId == "leo-home/s1")
        #expect(remoteSub?.fields["accountHome"] == "~/.cmux/accounts/claude-2")
        #expect(AgentPaneAddAccount(params: [
            "id": "key-1", "kind": "direct-api-key", "family": "claude",
            "secret": "sk-ant-123", "sessionId": "leo-home/s1",
        ]) == nil)
        #expect(AgentPaneAddAccount(params: [
            "id": "sub-bad", "kind": "direct-subscription", "family": "claude",
            "secret": "sk-ant-123", "sessionId": "leo-home/s1",
        ]) == nil)
    }

    @Test func remoteChatCannotCreateLocalAccounts() async {
        let model = AgentPaneModel(host: AccountNoHost(), sessionId: "session-1")
        model.remoteChat = true
        model.transport.gestures.record(click: true)
        let reply = await model.respond(to: AgentPaneRequest(body: ["method": "account.add", "params": params]))
        #expect((reply["error"] as? [String: Any])?["code"] as? String == "unsupported")
        #expect(model.transport.gestures.isAvailable)
    }

    @Test func routeMutationStillCannotUseTheWebSocketTransport() {
        let frame = #"{"jsonrpc":"2.0","id":1,"method":"_acpmux/route/add","params":{"id":"work","kind":"direct-subscription"}}"#
        if case .send = AcpmuxPaneMethods.decide(frame, isFirst: false, localAppToken: nil) {
            Issue.record("route/add must remain off the page transport allowlist")
        }
    }

    // cmux#59852: Add account's Claude setup token goes to the Keychain, and acpmux gets only its reference.
    private func tokenRequest(_ secret: String, family: String = "claude") -> AgentPaneAddAccount? {
        AgentPaneAddAccount(params: ["id": "claude-setup-token", "kind": "claude-token", "family": family,
                                     "name": " Personal ", "secret": secret])
    }

    @Test func aClaudeSetupTokenIsStoredWithoutWhitespaceAndAddedByReference() async throws {
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("t-\(UUID().uuidString).sock").path
        let relay = try OneShotRelay(path: socket, replies: [
            #"{"jsonrpc":"2.0","id":1,"result":{"_meta":{"acpmux":{"origin":"local"}}}}"#,
            #"{"jsonrpc":"2.0","id":2,"result":{"connections":[{"id":"claude-token","kind":"claude-token"}]}}"#,
        ])
        defer { relay.stop() }
        let model = AgentPaneModel(host: AccountNoHost(), sessionId: "session-1")
        model.transport.acpmuxSocket = socket
        model.transport.gestures.record(click: true)
        let keys = MemoryKeys()
        let request = try #require(tokenRequest(" sk-ant-oat01-ab\n  cd\t\u{a0}ef\u{200B} \r\n"))
        #expect(!String(reflecting: AgentPaneRequest.addAccount(request)).contains("sk-ant"))
        let reply = await request.reply(in: model, keys: keys)
        #expect(reply["error"] == nil)
        #expect(keys.stored == ["keychain:test/claude-token-1": "sk-ant-oat01-abcdef"])
        let calls = relay.requests.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        let add = try #require(calls.first { $0["method"] as? String == "_acpmux/connections/claude_token.add" })
        let params = try #require(add["params"] as? [String: Any])
        #expect(params["secret"] as? String == "keychain:test/claude-token-1")
        #expect(params["label"] as? String == "Personal")
        #expect(params.count == 2, "the token itself never reaches acpmux")
        #expect(!relay.requests.joined().contains("sk-ant-oat"))
        #expect(!calls.contains { $0["method"] as? String == "_acpmux/route/add" })
        #expect(keys.deleted.isEmpty)
    }

    @Test(arguments: ["sk-ant-api03-abc", "", "sk-ant-oat01-a!b"])
    func aValueThatIsNotASetupTokenIsRefusedBeforeTheKeychain(secret: String) async throws {
        let model = AgentPaneModel(host: AccountNoHost(), sessionId: "session-1")
        model.transport.acpmuxSocket = "/tmp/never-\(UUID().uuidString).sock"
        model.transport.gestures.record(click: true)
        let keys = MemoryKeys()
        let request = try #require(tokenRequest(secret))
        let reply = await request.reply(in: model, keys: keys)
        let error = try #require(reply["error"] as? [String: Any])
        #expect(error["code"] as? String == "account.failed")
        #expect(error["userMessage"] as? String == AgentPaneAddAccount.notAToken)
        #expect(keys.stored.isEmpty)
    }

    @Test func aTokenAcpmuxRefusesIsTakenBackOutOfTheKeychainAndItsReasonShown() async throws {
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("r-\(UUID().uuidString).sock").path
        let relay = try OneShotRelay(path: socket, replies: [
            #"{"jsonrpc":"2.0","id":1,"result":{"_meta":{"acpmux":{"origin":"local"}}}}"#,
            #"{"jsonrpc":"2.0","id":2,"error":{"code":-32602,"message":"too many Claude tokens"}}"#,
        ])
        defer { relay.stop() }
        let model = AgentPaneModel(host: AccountNoHost(), sessionId: "session-1")
        model.transport.acpmuxSocket = socket
        model.transport.gestures.record(click: true)
        let keys = MemoryKeys()
        let request = try #require(tokenRequest("sk-ant-oat01-abc"))
        let reply = await request.reply(in: model, keys: keys)
        let error = try #require(reply["error"] as? [String: Any])
        #expect(error["code"] as? String == "account.failed")
        // The page shows a refusal's `userMessage` (AgentPaneReply.failure, global.d.ts NativeReply).
        #expect(error["userMessage"] as? String == "too many Claude tokens")
        #expect(keys.deleted == ["keychain:test/claude-token-1"])
    }

    // A request that reaches the relay but whose response is lost or unreadable may already
    // have committed the account. Only a matching JSON-RPC refusal permits credential deletion.
    @Test(arguments: ["claude-token", "direct-api-key"], ["refused", "lost", "oversized"])
    func credentialCleanupDependsOnAnExplicitRefusal(kind: String, outcome: String) async throws {
        let token = kind == "claude-token"
        let method = token ? "_acpmux/connections/claude_token.add" : "_acpmux/route/add"
        let response: String
        switch outcome {
        case "refused":
            response = #"{"jsonrpc":"2.0","id":2,"error":{"code":-32602,"message":"account refused"}}"#
        case "oversized":
            response = String(repeating: "x", count: (1 << 20) + 1)
        default:
            // The relay reads the add request, writes a blank line (ignored), then closes.
            response = ""
        }
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("u-\(UUID().uuidString).sock").path
        let relay = try OneShotRelay(path: socket, replies: [
            #"{"jsonrpc":"2.0","id":1,"result":{"_meta":{"acpmux":{"origin":"local"}}}}"#,
            response,
        ])
        defer { relay.stop() }
        let model = AgentPaneModel(host: AccountNoHost(), sessionId: "session-1")
        model.transport.acpmuxSocket = socket
        model.transport.gestures.record(click: true)
        let keys = MemoryKeys()
        let request = try #require(AgentPaneAddAccount(params: [
            "id": "work", "kind": kind, "family": token ? "claude" : "codex",
            "secret": token ? "sk-ant-oat01-abc" : "sk-proj-abc",
        ]))
        let reply = await request.reply(in: model, keys: keys)
        let error = try #require(reply["error"] as? [String: Any])
        let calls = relay.requests.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        let add = try #require(calls.first { $0["method"] as? String == method })
        let params = try #require(add["params"] as? [String: Any])
        let reference = "keychain:test/claude-token-1"
        #expect(params["secret"] as? String == reference)
        #expect(keys.stored[reference] != nil)
        if outcome == "refused" {
            #expect(error["userMessage"] as? String == "account refused")
            #expect(keys.deleted == [reference])
        } else {
            if outcome == "oversized" {
                #expect(error["userMessage"] as? String == "\(method) reply too large")
            }
            #expect(keys.deleted.isEmpty)
        }
    }

    @Test func aSetupTokenForAnotherFamilyIsRefused() async throws {
        let model = AgentPaneModel(host: AccountNoHost(), sessionId: "session-1")
        model.transport.acpmuxSocket = "/tmp/never-\(UUID().uuidString).sock"
        model.transport.gestures.record(click: true)
        let keys = MemoryKeys()
        let request = try #require(tokenRequest("sk-ant-oat01-abc", family: "codex"))
        let reply = await request.reply(in: model, keys: keys)
        #expect((reply["error"] as? [String: Any])?["code"] as? String == "account.failed")
        #expect(keys.stored.isEmpty)
    }

    // An API key is pasted as the key itself: into the Keychain, and the route gets only its reference.
    @Test func anApiKeyIsStoredAndTheRouteGetsItsReference() async throws {
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("k-\(UUID().uuidString).sock").path
        let relay = try OneShotRelay(path: socket, replies: [
            #"{"jsonrpc":"2.0","id":1,"result":{"_meta":{"acpmux":{"origin":"local"}}}}"#,
            #"{"jsonrpc":"2.0","id":2,"result":{"id":"codex-key","kind":"direct-api-key"}}"#,
        ])
        defer { relay.stop() }
        let model = AgentPaneModel(host: AccountNoHost(), sessionId: "session-1")
        model.transport.acpmuxSocket = socket
        model.transport.gestures.record(click: true)
        let keys = MemoryKeys()
        let request = try #require(AgentPaneAddAccount(params: ["id": "codex-key", "kind": "direct-api-key",
                                                                "family": "codex", "name": "Work key",
                                                                "secret": " sk-proj-abc\n"]))
        let reply = await request.reply(in: model, keys: keys)
        #expect(reply["error"] == nil)
        #expect(keys.stored == ["keychain:test/claude-token-1": "sk-proj-abc"])
        let calls = relay.requests.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        let add = try #require(calls.first { $0["method"] as? String == "_acpmux/route/add" })
        let params = try #require(add["params"] as? [String: Any])
        #expect(params["secret"] as? String == "keychain:test/claude-token-1")
        #expect(params["provider"] as? String == "openai")
        #expect(params["servesCloud"] as? Bool == false)
        #expect(!relay.requests.joined().contains("sk-proj"))
    }

    @Test func aKeyReferenceGoesThroughAsWritten() async throws {
        #expect(AgentPaneAddAccount.isReference("keychain:cmux/openai"))
        #expect(AgentPaneAddAccount.isReference("env:OPENAI_API_KEY"))
        #expect(!AgentPaneAddAccount.isReference("sk-proj-abc"))
    }
}
