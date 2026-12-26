import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

@MainActor
@Suite struct AccountRoutingLiveTests {
    private func choices(_ text: String) throws -> [AgentAccountChoice] {
        AcpmuxSessionSource.parseAccounts(try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)))
    }

    @Test func onlyCompatibleRoutesAndOneRowPerID() throws {
        let rows = try choices(#"""
        {"family":"claude","active":{"routeId":"work","scope":"family"},"routes":[
          {"id":"work","name":"Work","email":"work@example.test","serves":true,"enabled":true,"signedIn":true},
          {"id":"work","name":"Duplicate","serves":true,"enabled":true},
          {"id":"other","serves":false,"enabled":true},
          {"id":"unknown","enabled":true},
          {"id":"expired","serves":true,"enabled":true,"signedIn":false},
          {"id":"off","serves":true,"enabled":false},
          {"id":"proxy","serves":true,"enabled":true,"kind":"custom-anthropic"}]}
        """#)
        #expect(rows.map(\.id) == ["work", "expired", "proxy"])
        #expect(rows.first?.displayName == "Work (work@example.test)")
        #expect(rows.first?.active == true)
        #expect(rows.first(where: { $0.id == "expired" })?.available == false)
        #expect(rows.last?.available == true)
    }

    @Test func codexLoginIsExplicitEvenWithAnotherDefault() throws {
        let rows = try choices(#"""
        {"family":"codex","active":{"routeId":"work","scope":"workspace"},"routes":[
          {"id":"work","serves":true,"enabled":true,"signedIn":true}],
          "builtins":{"codex":{"enabled":true,"signedIn":true},"claude":{"signedIn":true}}}
        """#)
        #expect(rows.map(\.id) == ["work", "codex-login"])
        #expect(rows.filter(\.active).map(\.id) == ["work"])
        #expect(rows.last?.available == true)
    }

    @Test func emptyMalformedOrUnscopedListsCreateNoAccounts() throws {
        for reply in ["{}", #"{"family":"claude","routes":[]}"#,
                      #"{"family":"codex","builtins":{"codex":{"signedIn":true}}}"#,
                      #"{"routes":[{"id":"wrong","serves":true,"enabled":true}]}"#] {
            let rows = try choices(reply)
            #expect(rows.isEmpty)
        }
    }

    @Test func disabledCurrentAccountCanBeReplaced() throws {
        let rows = try choices(#"""
        {"family":"claude","active":{"routeId":"old","scope":"chat"},"routes":[
          {"id":"old","serves":true,"enabled":false,"signedIn":false}]}
        """#)
        #expect(rows.first?.available == false)
        #expect(rows.first?.active == true)
        #expect(rows.last?.name == "Mac default")
        #expect(rows.last?.id == nil)
    }

    private final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var active: String?
        private var calls: [String] = []
        var log: [String] { lock.withLock { calls } }
        func pickOnMac(_ id: String) { lock.withLock { active = id } }
        let local: Bool
        let forks: Bool
        let familyDefault: String?
        let defaultMismatch: Bool
        let defaultMismatchTarget: String?
        init(
            local: Bool = true,
            forks: Bool = true,
            initialActive: String? = nil,
            familyDefault: String? = nil,
            defaultMismatch: Bool = false,
            defaultMismatchTarget: String? = nil
        ) {
            self.local = local
            self.forks = forks
            self.active = initialActive
            self.familyDefault = familyDefault
            self.defaultMismatch = defaultMismatch
            self.defaultMismatchTarget = defaultMismatchTarget
        }

        func respond(_ data: Data) -> [Data] {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            let params = object["params"] as? [String: Any]
            let session = params?["sessionId"] as? String ?? "-"
            return lock.withLock {
                switch method {
                case "initialize":
                    let origin = local ? "local" : "remote"
                    return [reply(#"{"protocolVersion":1,"_meta":{"acpmux":{"origin":"\#(origin)"}}}"#)]
                case "_acpmux/watch":
                    return [reply(#"{"sessions":[{"sessionId":"s1","name":"Accounts","harness":"claude","cwd":"/tmp/w","status":"idle"}]}"#)]
                case "_acpmux/attach":
                    return [reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":false,"lastSeq":0,"events":[]}"#)]
                case "_acpmux/route/list":
                    calls.append("list \(session)")
                    let binding = active.map { #"{"routeId":"\#($0)","scope":"chat"}"# } ?? "null"
                    let bindingsJSON = familyDefault.map { #"{"families":{"claude":"\#($0)"}}"# } ?? "{}"
                    return [reply(#"""
                    {"family":"claude","active":\#(binding),"bindings":\#(bindingsJSON),"routes":[
                      {"id":"work","name":"Work","serves":true,"enabled":true,"signedIn":true},
                      {"id":"refused","serves":true,"enabled":true,"signedIn":true},
                      {"id":"apart","serves":true,"enabled":true,"signedIn":true},
                      {"id":"expired","serves":true,"enabled":true,"signedIn":false},
                      {"id":"other","serves":false,"enabled":true}]}
                    """#.replacingOccurrences(of: "\n", with: ""))]
                case "_acpmux/chat/route.set":
                    let route = params?["routeId"] as? String
                    let named = route ?? (params?["routeId"] is NSNull ? "default" : "missing")
                    calls.append("pick \(session) \(named) \(params?["when"] as? String ?? "-")\(params?["stopWork"] as? Bool == true ? " stop" : "")")
                    if route == "refused" {
                        return [Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32602,"message":"Route refused"}}"#.utf8)]
                    }
                    if route == "apart" {
                        return [Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32602,"message":"Separate account homes","data":{"reason":"route.account_home_mismatch","targetRouteId":"apart"}}}"#.utf8)]
                    }
                    if route == nil && defaultMismatch {
                        let targetField = defaultMismatchTarget.map { #","targetRouteId":"\#($0)""# } ?? ""
                        return [Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32602,"message":"Separate account homes","data":{"reason":"route.account_home_mismatch"\#(targetField)}}}"#.utf8)]
                    }
                    active = route
                    let routeJSON = route.map { "\"\($0)\"" } ?? "null"
                    return [reply(#"{"routeId":\#(routeJSON),"applied":"after-turn"}"#)]
                case "session/cancel":
                    calls.append("cancel \(session)")
                    return []
                case "acp.session.fork":
                    calls.append("fork \(session) \(params?["routeId"] as? String ?? "-") \(params?["live"] as? Bool == true ? "live" : "-")")
                    if !forks {
                        return [Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32602,"message":"Fork refused"}}"#.utf8)]
                    }
                    return [reply(#"{"sessionId":"s2"}"#)]
                case "session/prompt":
                    calls.append("prompt \(session) \(active ?? "default")")
                    return [reply(#"{"stopReason":"end_turn"}"#)]
                default:
                    return [reply("{}")]
                }
            }
        }
    }

    private func open(_ mac: Mac) async throws -> (AcpmuxHub, AgentChatStore) {
        let link = MockMacLink { _, data in mac.respond(data) }
        let hub = AcpmuxHub()
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        let summary = AgentSessionSummary(id: "tab", name: "Accounts", harness: "claude",
                                          agentName: "Claude", cwd: "/tmp/w", workspaceTitle: "w", macName: "mini")
        return (hub, AgentChatStore(source: hub.source(sessionID: "s1", summary: summary)))
    }

    @Test func pickSendThenRestoreOnlyThisChat() async throws {
        let mac = Mac()
        let (hub, store) = try await open(mac)
        defer { withExtendedLifetime(hub) {} }
        try await waitUntil("account choices") { !store.accounts.isEmpty }
        #expect(store.accounts.map(\.id) == ["work", "refused", "apart", "expired", nil])
        store.setAccount("expired")
        store.setAccount("other")
        store.setAccount("work")
        #expect(store.pendingAccountSwitch == nil, "a chat with no message switches at once")
        store.send(prompt: "Check the results.")
        try await waitUntil("work selected and prompt sent") {
            store.accounts.first?.active == true && mac.log.contains("prompt s1 work")
        }
        store.setAccount(nil)
        #expect(store.pendingAccountSwitch?.name == "Mac default", "a started chat asks first")
        store.confirmAccountSwitch()
        #expect(store.pendingAccountSwitch == nil)
        try await waitUntil("Mac default restored") { store.accounts.last?.active == true }
        #expect(mac.log.filter { !$0.hasPrefix("list") } == [
            "pick s1 work after-turn", "prompt s1 work", "pick s1 default now stop",
        ])
        #expect(mac.log.first == "list s1")
        await hub.bind(nil)
        try await waitUntil("account data cleared") { store.accounts.isEmpty }
    }

    @Test func cancelKeepsAStartedChatOnItsAccount() async throws {
        let mac = Mac()
        let (hub, store) = try await open(mac)
        defer { withExtendedLifetime(hub) {} }
        try await waitUntil("account choices") { !store.accounts.isEmpty }
        store.send(prompt: "Start.")
        try await waitUntil("first message") { store.hasTurns && mac.log.contains("prompt s1 default") }
        store.setAccount("work")
        #expect(store.pendingAccountSwitch?.id == "work")
        store.cancelAccountSwitch()
        store.send(prompt: "Go on.")
        try await waitUntil("second message") { mac.log.filter { $0 == "prompt s1 default" }.count == 2 }
        #expect(!mac.log.contains { $0.hasPrefix("pick") })
        #expect(store.accounts.last?.active == true)
    }

    @Test func anAccountWithItsOwnHomeContinuesInAFork() async throws {
        let mac = Mac()
        let (hub, store) = try await open(mac)
        defer { withExtendedLifetime(hub) {} }
        try await waitUntil("account choices") { !store.accounts.isEmpty }
        store.send(prompt: "Start.")
        try await waitUntil("first message") { store.hasTurns && mac.log.contains("prompt s1 default") }
        store.setAccount("apart")
        store.confirmAccountSwitch()
        try await waitUntil("the fork") { store.accountFork != nil }
        #expect(store.takeAccountFork() == "s2")
        #expect(store.accountFork == nil, "opened once")
        #expect(store.clientError == nil)
        #expect(mac.log.filter { !$0.hasPrefix("list") } == [
            "prompt s1 default", "pick s1 apart now stop", "fork s1 apart live", "cancel s1",
        ])
    }

    @Test func aRefusedForkLeavesTheTurnRunning() async throws {
        let mac = Mac(forks: false)
        let (hub, store) = try await open(mac)
        defer { withExtendedLifetime(hub) {} }
        try await waitUntil("account choices") { !store.accounts.isEmpty }
        store.send(prompt: "Start.")
        try await waitUntil("first message") { store.hasTurns && mac.log.contains("prompt s1 default") }
        store.setAccount("apart")
        store.confirmAccountSwitch()
        try await waitUntil("the refusal") { store.clientError?.contains("Fork refused") == true }
        #expect(store.accountFork == nil)
        #expect(!mac.log.contains("cancel s1"))
    }

    @Test func refusalReturnsAnImmediateSendWithoutUsingOldAccount() async throws {
        let mac = Mac()
        let (hub, store) = try await open(mac)
        defer { withExtendedLifetime(hub) {} }
        try await waitUntil("account choices") { !store.accounts.isEmpty }
        store.setAccount("refused")
        store.send(prompt: "Keep this draft.")
        try await waitUntil("failed switch") { store.returnedDraft != nil }
        #expect(store.returnedDraft?.text == "Keep this draft.")
        #expect(store.clientError?.contains("Route refused") == true)
        #expect(store.accounts.last?.active == true)
        #expect(!mac.log.contains(where: { $0.hasPrefix("prompt") }))
    }

    @Test func anExternalSwitchRefreshesTheOpenChat() async throws {
        let mac = Mac()
        let (hub, store) = try await open(mac)
        defer { withExtendedLifetime(hub) {} }
        try await waitUntil("initial default") { store.accounts.last?.active == true }
        mac.pickOnMac("work")
        let source = hub.source(sessionID: "s1", summary: store.summary)
        source.receive(record: .object(["kind": .string("route_changed")]))
        try await waitUntil("Mac selection") { store.accounts.first?.active == true }
        #expect(mac.log.allSatisfy { $0 == "list s1" })
    }

    @Test func restrictedConnectionSkipsAccountReads() async throws {
        let mac = Mac(local: false)
        let (hub, store) = try await open(mac)
        defer { withExtendedLifetime(hub) {} }
        store.send(prompt: "Test")
        try await waitUntil("ordinary send") { mac.log.contains("prompt s1 default") }
        #expect(store.accounts.isEmpty)
        #expect(!mac.log.contains("list s1"))
    }

    @Test func macDefaultForksOntoResolvedInheritedAccountFromDaemon() async throws {
        let mac = Mac(initialActive: "apart", familyDefault: "work", defaultMismatch: true, defaultMismatchTarget: "work")
        let (hub, store) = try await open(mac)
        defer { withExtendedLifetime(hub) {} }
        try await waitUntil("account choices") { !store.accounts.isEmpty }
        store.send(prompt: "Start.")
        try await waitUntil("first message") { store.hasTurns && mac.log.contains("prompt s1 apart") }
        store.setAccount(nil)
        store.confirmAccountSwitch()
        try await waitUntil("forked onto work") { store.accountFork != nil }
        #expect(store.takeAccountFork() == "s2")
        #expect(mac.log.contains("fork s1 work live"))
    }

    @Test func macDefaultForksOntoFamilyDefaultWhenOlderDaemonOmitsTargetRouteId() async throws {
        let mac = Mac(initialActive: "apart", familyDefault: "work", defaultMismatch: true, defaultMismatchTarget: nil)
        let (hub, store) = try await open(mac)
        defer { withExtendedLifetime(hub) {} }
        try await waitUntil("account choices") { !store.accounts.isEmpty }
        store.send(prompt: "Start.")
        try await waitUntil("first message") { store.hasTurns && mac.log.contains("prompt s1 apart") }
        store.setAccount(nil)
        store.confirmAccountSwitch()
        try await waitUntil("forked onto family default") { store.accountFork != nil }
        #expect(store.takeAccountFork() == "s2")
        #expect(mac.log.contains("fork s1 work live"))
    }
}
