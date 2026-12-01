import Foundation
import Testing
@testable import CmuxNextAgentPane

private actor AccountNoHost: AgentPaneHostProviding {
    func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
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

    @Test func remoteChatCannotCreateLocalAccounts() async {
        let model = AgentPaneModel(host: AccountNoHost(), sessionId: "session-1")
        model.remoteChat = true
        model.transport.gestures.record(click: true)
        let reply = await model.respond(to: AgentPaneRequest(body: ["method": "account.add", "params": params]))
        #expect((reply["error"] as? [String: Any])?["code"] as? String == "unsupported")
        #expect(model.transport.gestures.isAvailable)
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
        #expect(error["message"] as? String == "too many Claude tokens")
        #expect(keys.deleted == ["keychain:test/claude-token-1"])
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
