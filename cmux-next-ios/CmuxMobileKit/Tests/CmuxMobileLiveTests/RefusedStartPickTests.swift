import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// T45 review: when the Mac refuses a pick a new chat starts with (its mode, model, effort or an
/// option), the chat still starts and shows the Mac's words, as a refused switch in an open chat
/// does (``PhoneAllowedModeTests``). Before, the start only logged it and the pick was gone
/// without a word.
@MainActor
@Suite struct RefusedStartPickTests {
    nonisolated static let fullAccessOff = "Full access is off for this device: turn it on for this device in Settings > Devices on the Mac"
    nonisolated static let modelGone = "Model opus-old is not available"

    /// A Mac whose Claude reports its modes, that refuses Bypass permissions to this phone (Full
    /// access off for it on the Mac) and the model `opus-old`, and starts the chat `sess-new`.
    /// `harnesses: false`: its agent list doesn't answer.
    nonisolated static func acpmux(_ seen: NoFolderAgentStartTests.Seen, harnesses: Bool = true) -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            let params = object["params"] as? [String: Any] ?? [:]
            seen.acpmux(method, params)
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            func refuse(_ message: String, reason: String?) -> Data {
                let data = reason.map { #","data":{"reason":"\#($0)"}"# } ?? ""
                return Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32000,"message":"\#(message)"\#(data)}}"#.utf8)
            }
            switch method {
            case "initialize": return [reply(#"{"protocolVersion":1}"#)]
            case "_acpmux/watch":
                return [reply(#"{"sessions":[{"sessionId":"sess-new","name":"New","harness":"claude","cwd":"/tmp/w","status":"idle"}]}"#)]
            case "_acpmux/harnesses" where !harnesses:
                return [refuse("Agents are still loading", reason: nil)]
            case "_acpmux/harnesses":
                return [reply(#"{"defaultHarness":"claude","harnesses":{"claude":{"family":"claude","reported":{"modes":[{"id":"default","name":"Default"},{"id":"bypassPermissions","name":"Bypass Permissions"}]}}}}"#)]
            case "_acpmux/models":
                return [reply(#"{"harnesses":[{"harness":"claude","models":[{"id":"opus"},{"id":"opus-old"}]}]}"#)]
            case "session/new": return [reply(#"{"sessionId":"sess-new"}"#)]
            case "session/set_mode":
                // acpmux's refusal of a request that needs Full access (server/remote_guard.rs).
                guard params["modeId"] as? String == "bypassPermissions" else { return [reply("{}")] }
                return [refuse(fullAccessOff, reason: "remote.full_access_required")]
            case "session/set_model":
                guard params["modelId"] as? String == "opus-old" else { return [reply("{}")] }
                return [refuse(modelGone, reason: nil)]
            case "_acpmux/attach":
                return [reply(#"{"session":{"sessionId":"sess-new","status":"idle","pending":[]},"hasMore":false,"lastSeq":0,"events":[]}"#)]
            default: return [reply("{}")]
            }
        }
    }

    static let summary = AgentSessionSummary(id: "sess-new", name: "New", harness: "claude", agentName: "Claude",
                                             cwd: "/tmp/w", workspaceTitle: "w", macName: "Mac")

    /// A daemon whose tab `s11` (``NoFolderAgentStartTests/tree``) starts its chat `sess-new` on the
    /// first message (`agent-session-start`), as a New Tab's chat does.
    nonisolated static func appTabDaemon(_ seen: NoFolderAgentStartTests.Seen) -> MockMacLink {
        MockMacLink { _, data in
            data.split(separator: 0x0A).compactMap { request -> Data? in
                guard let object = try? JSONSerialization.jsonObject(with: Data(request)) as? [String: Any],
                      let id = object["id"] as? String else { return nil }
                seen.daemon(object)
                let line: String
                if let operation = object["operation"] as? String {
                    line = #"{"protocol":"cmux.protocol/2","type":"response","id":"\#(id)","ok":false,"error":{"code":"origin.forbidden","message":"\#(operation) is not available to a phone"}}"#
                    return Data(line.utf8) + Data([0x0A])
                }
                switch object["cmd"] as? String ?? "" {
                case "list-workspaces":
                    line = #"{"id":"\#(id)","ok":true,"data":\#(NoFolderAgentStartTests.tree.replacingOccurrences(of: "\n", with: ""))}"#
                case "list-agents":
                    line = #"{"id":"\#(id)","ok":true,"data":{"agents":[]}}"#
                case "agent-session-start":
                    line = #"{"id":"\#(id)","ok":true,"data":{"session":"sess-new"}}"#
                default:
                    line = #"{"id":"\#(id)","ok":true,"data":{}}"#
                }
                return Data(line.utf8) + Data([0x0A])
            }
        }
    }

    func connected(_ seen: NoFolderAgentStartTests.Seen, daemon: MockMacLink? = nil,
                   harnesses: Bool = true) async throws -> (LiveWorkspaceCreationBackend, AcpmuxHub) {
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        await sync.bind(try await (daemon ?? NoFolderAgentStartTests.daemon(seen, answers: true)).openChannel(service: "daemon", args: [:]),
                        macID: "m", owner: MockMacLink())
        let hub = AcpmuxHub()
        await hub.bind(try await Self.acpmux(seen, harnesses: harnesses).openChannel(service: "acpmux", args: [:]))
        #expect(hub.isReady)
        return (LiveWorkspaceCreationBackend(sync: sync, link: controller, acpmux: hub), hub)
    }

    func waitForError(_ store: AgentChatStore) async {
        for _ in 0..<500 where store.clientError == nil { await Task.yield() }
    }

    /// The person picked a model and Bypass permissions; the Mac refuses both. The chat starts on
    /// the agent's own, and says why the first time it opens; opened again, it says nothing more.
    @Test func theMacsRefusalsShowWhenTheNewChatOpens() async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, hub) = try await connected(seen)
        // A chat source holds the hub weakly: held for the whole test.
        defer { withExtendedLifetime(hub) {} }
        let start = AgentChatStart(harness: "claude", model: "opus-old", mode: "bypassPermissions")
        let (harness, session) = try await backend.startAgentSession(start, cwd: "/tmp/w", macID: "m")
        #expect(harness == "claude" && session == "sess-new")
        #expect(seen.acpmuxCalls.map(\.0).filter { $0.hasPrefix("session/set_") } == ["session/set_model", "session/set_mode"])
        let store = AgentChatStore(source: hub.source(sessionID: session, summary: Self.summary))
        await waitForError(store)
        #expect(store.clientError == [Self.modelGone, Self.fullAccessOff].joined(separator: "\n"))
        let again = AgentChatStore(source: hub.source(sessionID: session, summary: Self.summary))
        for _ in 0..<100 { await Task.yield() }
        #expect(again.clientError == nil)
        withExtendedLifetime(store) {}
    }

    /// The chat was already open here when the Mac refused (the Mac's tree listed it first): it
    /// shows at once.
    @Test func aChatOpenAlreadyShowsTheRefusalAtOnce() async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, hub) = try await connected(seen)
        // A chat source holds the hub weakly: held for the whole test.
        defer { withExtendedLifetime(hub) {} }
        let store = AgentChatStore(source: hub.source(sessionID: "sess-new", summary: Self.summary))
        _ = try await backend.startAgentSession(AgentChatStart(harness: "claude", mode: "bypassPermissions"), cwd: "/tmp/w", macID: "m")
        await waitForError(store)
        #expect(store.clientError == Self.fullAccessOff)
        #expect(hub.refusedPicks.isEmpty, "shown, not kept for later")
    }

    /// Picks the Mac takes leave the chat quiet.
    @Test func picksTheMacTakesSayNothing() async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, hub) = try await connected(seen)
        // A chat source holds the hub weakly: held for the whole test.
        defer { withExtendedLifetime(hub) {} }
        _ = try await backend.startAgentSession(AgentChatStart(harness: "claude", model: "opus", mode: "default"), cwd: "/tmp/w", macID: "m")
        #expect(seen.acpmuxCalls.map(\.0).filter { $0.hasPrefix("session/set_") } == ["session/set_model", "session/set_mode"])
        let store = AgentChatStore(source: hub.source(sessionID: "sess-new", summary: Self.summary))
        for _ in 0..<200 { await Task.yield() }
        #expect(store.clientError == nil)
    }

    /// A pick sent to a started chat before it opened here (a tab's first message started it, and
    /// the picks made meanwhile follow): its refusal shows when the chat opens.
    @Test func aLatePickRefusedBeforeTheChatOpensShowsWhenItOpens() async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, hub) = try await connected(seen)
        defer { withExtendedLifetime((backend, hub)) {} }
        let source = hub.source(sessionID: "sess-new", summary: Self.summary)
        source.send(.setMode("bypassPermissions"))
        for _ in 0..<500 where hub.refusedPicks.isEmpty { await Task.yield() }
        let store = AgentChatStore(source: source)
        await waitForError(store)
        #expect(store.clientError == Self.fullAccessOff)
    }

    /// T45 fix-forward: a New Tab's chat, started by its first message, whose picks the phone
    /// couldn't check because the Mac's agent list didn't answer. The chat starts on the agent's
    /// own values and says which picks it couldn't apply; nothing is sent blind.
    @Test func aNewTabsPicksThatCouldNotBeCheckedShowWhenTheChatOpens() async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, hub) = try await connected(seen, daemon: Self.appTabDaemon(seen), harnesses: false)
        defer { withExtendedLifetime((backend, hub)) {} }
        let picks = AgentChatStart(harness: "claude", effort: "high", mode: "plan")
        let result = try await backend.startAppTab(tabID: "s11", macID: "m", cwd: "/tmp/w", picks: picks)
        #expect(result == .bound(session: "sess-new"))
        #expect(seen.daemonLines.contains { $0["cmd"] as? String == "agent-session-start" })
        #expect(!seen.acpmuxCalls.contains { $0.0.hasPrefix("session/set_") })
        let store = AgentChatStore(source: hub.source(sessionID: "sess-new", summary: Self.summary))
        await waitForError(store)
        #expect(store.clientError == LiveWorkspaceCreationBackend.picksNotRead(["effort high", "mode plan"]))
        #expect(store.clientError == "Couldn't apply effort high, mode plan: the Mac didn't list the agent's options.")
        withExtendedLifetime(store) {}
    }

    /// A New Tab's pick the Mac's agent no longer lists (its list changed after the picker showed
    /// it): not sent, and the chat says so when it opens.
    @Test func aNewTabsPickTheAgentNoLongerListsShowsWhenTheChatOpens() async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, hub) = try await connected(seen, daemon: Self.appTabDaemon(seen))
        defer { withExtendedLifetime((backend, hub)) {} }
        let result = try await backend.startAppTab(tabID: "s11", macID: "m", cwd: "/tmp/w",
                                                   picks: AgentChatStart(harness: "claude", mode: "plan"))
        #expect(result == .bound(session: "sess-new"))
        #expect(!seen.acpmuxCalls.contains { $0.0 == "session/set_mode" })
        let claude = try #require(try await backend.agentCatalog(on: "m").harness("claude"))
        let store = AgentChatStore(source: hub.source(sessionID: "sess-new", summary: Self.summary))
        await waitForError(store)
        #expect(store.clientError == LiveWorkspaceCreationBackend.pickNotListed("mode plan", agent: claude.name))
        withExtendedLifetime(store) {}
    }
}
