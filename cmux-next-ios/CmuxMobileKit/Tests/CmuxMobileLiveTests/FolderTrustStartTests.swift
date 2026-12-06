import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// T45 fix-forward (Aziz: "Everything should be allowed by default"): a chat start the Mac's acpmux
/// refuses for its folder's trust (`trust.pending` for a folder nobody answered for, `trust.untrusted`
/// for one the person marked Don't Trust) carries the Mac's trust question (``FolderTrustAsk``), and
/// the phone's Trust Folder records `trusted` on that Mac (`acp.trust.set`) before the start goes
/// on. Before, New Task, New Agent Chat With… and a new chat tab on an older Mac only refused.
@MainActor
@Suite struct FolderTrustStartTests {
    /// A Mac whose acpmux refuses `session/new` for `reason` in any folder until it is trusted.
    nonisolated static func acpmux(_ seen: NoFolderAgentStartTests.Seen, reason: String) -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            let params = object["params"] as? [String: Any] ?? [:]
            seen.acpmux(method, params)
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            switch method {
            case "initialize": return [reply(#"{"protocolVersion":1}"#)]
            case "_acpmux/watch": return [reply(#"{"sessions":[]}"#)]
            case "_acpmux/harnesses":
                return [reply(#"{"defaultHarness":"claude","harnesses":{"claude":{"argv":["claude-agent-acp"],"family":"claude"}}}"#)]
            case "session/new":
                let trusted = seen.acpmuxCalls.contains {
                    $0.0 == "acp.trust.set" && $0.1["cwd"] as? String == params["cwd"] as? String && $0.1["level"] as? String == "trusted"
                }
                if trusted { return [reply(#"{"sessionId":"sess-new"}"#)] }
                return [Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32000,"message":"Folder is not trusted","data":{"reason":"\#(reason)"}}}"#.utf8)]
            default: return [reply("{}")]
            }
        }
    }

    final class Hold: @unchecked Sendable { var hub: AcpmuxHub? }
    let hold = Hold()

    func connected(_ seen: NoFolderAgentStartTests.Seen, reason: String) async throws -> (LiveWorkspaceCreationBackend, Workspace) {
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        await sync.bind(try await NoFolderAgentStartTests.daemon(seen, answers: true).openChannel(service: "daemon", args: [:]),
                        macID: "m", owner: MockMacLink())
        let hub = AcpmuxHub()
        await hub.bind(try await Self.acpmux(seen, reason: reason).openChannel(service: "acpmux", args: [:]))
        hold.hub = hub
        #expect(hub.isReady)
        let workspace = try #require(sync.tree?.workspaces.first { $0.id == "wk1" })
        return (LiveWorkspaceCreationBackend(sync: sync, link: controller, acpmux: hub), workspace)
    }

    /// The refusal carries the question (the Don't Trust one marked), is the person's to read and
    /// safe to retry; Trust Folder records `trusted` for that folder and the start then goes on.
    @Test(arguments: zip(["trust.pending", "trust.untrusted"], [false, true]))
    func aStartRefusedForTrustCarriesTheQuestion(reason: String, marked: Bool) async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, _) = try await connected(seen, reason: reason)
        do {
            _ = try await backend.startAgentSession(AgentChatStart(harness: "claude"), cwd: "/Users/me/app", macID: "m")
            Issue.record("a chat started in a folder the Mac refused")
        } catch let error as WorkspaceCreationError {
            let ask = try #require(error.trustAsk)
            #expect(ask.macID == "m" && ask.folder == "/Users/me/app" && ask.folderName == "app")
            #expect(ask.marked == marked)
            #expect(error.isForPerson && error.retrySafe && !error.mayHaveStarted)
            #expect(error.message == (marked ? LiveWorkspaceCreationBackend.markedUntrusted(folder: "app")
                                             : LiveWorkspaceCreationBackend.notTrustedYet(folder: "app", agent: ask.agent)))
        }
        #expect(!seen.acpmuxCalls.contains { $0.0 == "acp.trust.set" }, "nothing is trusted without the person's answer")
        try await backend.trustFolder("/Users/me/app", on: "m")
        let set = try #require(seen.acpmuxCalls.first { $0.0 == "acp.trust.set" })
        #expect(set.1["cwd"] as? String == "/Users/me/app")
        #expect(set.1["level"] as? String == "trusted")
        let (harness, session) = try await backend.startAgentSession(AgentChatStart(harness: "claude"), cwd: "/Users/me/app", macID: "m")
        #expect(harness == "claude" && session == "sess-new")
    }

    /// A new chat tab on a Mac that starts it before the tab opens, through
    /// ``WorkspaceCreator/askingTrust(parking:_:)`` (the page's own paths: ``FolderTrustTabTests``):
    /// asked once, Trust Folder recorded for the folder the Mac gave, and the tab opens.
    @Test func aNewChatTabAsksAndOpensAfterTrustFolder() async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, workspace) = try await connected(seen, reason: "trust.pending")
        let defaults = try #require(UserDefaults(suiteName: "FolderTrustStartTests-\(UUID().uuidString)"))
        let creator = WorkspaceCreator(store: AppStore.mock(tabMemory: .inMemory()), backend: backend, defaults: defaults)
        var asked: [FolderTrustAsk] = []
        creator.askTrust = { asked.append($0); return true }
        let tab = try await creator.askingTrust { try await backend.createTab(.agent(AgentChatStart()), in: workspace) }
        #expect(tab.id == "s11")
        #expect(asked.map(\.folder) == [NoFolderAgentStartTests.agentHome])
        #expect(asked.map(\.marked) == [false])
        #expect(seen.acpmuxCalls.filter { $0.0 == "acp.trust.set" }.compactMap { $0.1["cwd"] as? String } == [NoFolderAgentStartTests.agentHome])
        #expect(seen.acpmuxCalls.filter { $0.0 == "session/new" }.count == 2)
    }

    /// Not Now: nothing recorded, the tab doesn't open, and the refusal says why.
    @Test func notNowLeavesTheFolderAsItWas() async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, workspace) = try await connected(seen, reason: "trust.untrusted")
        let defaults = try #require(UserDefaults(suiteName: "FolderTrustStartTests-\(UUID().uuidString)"))
        let creator = WorkspaceCreator(store: AppStore.mock(tabMemory: .inMemory()), backend: backend, defaults: defaults)
        creator.askTrust = { _ in false }
        do {
            _ = try await creator.askingTrust { try await backend.createTab(.agent(AgentChatStart()), in: workspace) }
            Issue.record("a chat tab opened in a folder the person kept Don't Trust")
        } catch let error as WorkspaceCreationError {
            #expect(error.trustAsk?.marked == true)
            #expect(error.message == LiveWorkspaceCreationBackend.markedUntrusted(folder: "wk1"))
        }
        #expect(!seen.acpmuxCalls.contains { $0.0 == "acp.trust.set" })
        #expect(!seen.daemonLines.contains { $0["cmd"] as? String == "new-conversation-tab" })
    }
}
