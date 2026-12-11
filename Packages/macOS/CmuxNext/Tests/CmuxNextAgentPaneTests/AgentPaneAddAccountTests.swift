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

    // The model picker's Add account: a pasted Claude or Codex API key goes to the Keychain, and
    // acpmux's route writer gets only its reference.
    @Test(arguments: ["claude", "codex"])
    func aPastedApiKeyIsStoredInTheKeychainAndAddedByReference(family: String) async throws {
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("k-\(UUID().uuidString).sock").path
        let relay = try OneShotRelay(path: socket, replies: [
            #"{"jsonrpc":"2.0","id":1,"result":{"_meta":{"acpmux":{"origin":"local"}}}}"#,
            #"{"jsonrpc":"2.0","id":2,"result":{"id":"work-key","kind":"direct-api-key","name":"Work key"}}"#,
        ])
        defer { relay.stop() }
        let model = AgentPaneModel(host: AccountNoHost(), sessionId: "session-1")
        model.transport.acpmuxSocket = socket
        model.transport.gestures.record(click: true)
        let keys = MemoryKeys()
        let request = try #require(AgentPaneAddAccount(params: [
            "id": "work-key", "kind": "direct-api-key", "family": family, "name": "Work key", "secret": " sk-live-123\n456 ",
        ]))
        let reply = await request.reply(in: model, keys: keys)
        #expect(reply["error"] == nil)
        #expect(keys.stored == ["keychain:test/claude-token-1": "sk-live-123456"])
        let calls = relay.requests.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        let add = try #require(calls.first { $0["method"] as? String == "_acpmux/route/add" })
        let params = try #require(add["params"] as? [String: Any])
        #expect(params["secret"] as? String == "keychain:test/claude-token-1")
        #expect(params["families"] as? [String] == [family])
        #expect(params["kind"] as? String == "direct-api-key")
        #expect(!relay.requests.joined().contains("sk-live"))
        #expect(keys.deleted.isEmpty)
    }

    @Test func aKeyReferenceGoesToTheRouteWriterAsWritten() {
        #expect(AgentPaneAddAccount.isReference("keychain:svc/acct"))
        #expect(AgentPaneAddAccount.isReference("env:OPENAI_API_KEY"))
        #expect(AgentPaneAddAccount.isReference("file:/Users/x/key"))
        #expect(!AgentPaneAddAccount.isReference("sk-ant-api03-abc"))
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
}
