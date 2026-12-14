import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// I17: a new agent chat in a workspace with no folder on the Mac just starts. The phone asks the
/// Mac where the workspace's chat starts (`workspace.agent_start.get`, the answer the Mac's own New
/// Agent Chat reads), and starts the chat there: the workspace's own private folder when it has no
/// other (acpmux makes it). It never tells the person to open a terminal tab first (Aziz: "I
/// dislike the banner which says The workspace has no folder on this Mac").
@MainActor
@Suite struct NoFolderAgentStartTests {
    final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var daemon: [[String: Any]] = []
        private var acpmux: [(String, [String: Any])] = []
        func daemon(_ object: [String: Any]) { lock.withLock { daemon.append(object) } }
        func acpmux(_ method: String, _ params: [String: Any]) { lock.withLock { acpmux.append((method, params)) } }
        var daemonLines: [[String: Any]] { lock.withLock { daemon } }
        var acpmuxCalls: [(String, [String: Any])] { lock.withLock { acpmux } }
    }

    /// wk1 has one tab, an agent chat: no terminal, so no folder on the Mac.
    nonisolated static let tree = #"""
    {"workspaces":[
      {"id":1,"key":"wk1","name":"workspace-1","resource_id":"ws_0b8c6f3e","screens":[{"active":true,"active_pane":4,"panes":[{"id":4,"active_tab":0,"tabs":[
        {"surface":11,"kind":"conversation","title":"","conversation":{"agent_session":{"host":"install:x","session":"sess-a","harness":"claude"}}}]}]}]}
    ]}
    """#

    nonisolated static let agentHome = "/Users/me/Library/Application Support/cmux-next/agent-home/wk1"

    /// `answers`: whether the Mac's phone lane answers `workspace.agent_start.get` (an older one
    /// refuses it as not available to a phone).
    /// `unanswered`: how many `workspace.agent_start.get` questions go without a reply first (a
    /// slow Mac or a lost line).
    nonisolated static func daemon(_ seen: Seen, answers: Bool, unanswered: Int = 0) -> MockMacLink {
        MockMacLink { _, data in
            data.split(separator: 0x0A).compactMap { request -> Data? in
                guard let object = try? JSONSerialization.jsonObject(with: Data(request)) as? [String: Any],
                      let id = object["id"] as? String else { return nil }
                seen.daemon(object)
                let line: String
                if let operation = object["operation"] as? String {
                    let asked = seen.daemonLines.filter { $0["operation"] as? String == "workspace.agent_start.get" }.count
                    if operation == "workspace.agent_start.get", asked <= unanswered { return nil }
                    if operation == "workspace.agent_start.get", answers {
                        line = #"{"protocol":"cmux.protocol/2","type":"response","id":"\#(id)","ok":true,"result":{"kind":"agent_home","cwd":"\#(agentHome)","agent_home":"\#(agentHome)"}}"#
                    } else {
                        line = #"{"protocol":"cmux.protocol/2","type":"response","id":"\#(id)","ok":false,"error":{"code":"origin.forbidden","message":"\#(operation) is not available to a phone"}}"#
                    }
                    return Data(line.utf8) + Data([0x0A])
                }
                switch object["cmd"] as? String ?? "" {
                case "list-workspaces":
                    line = #"{"id":"\#(id)","ok":true,"data":\#(tree.replacingOccurrences(of: "\n", with: ""))}"#
                case "list-agents":
                    line = #"{"id":"\#(id)","ok":true,"data":{"agents":[]}}"#
                case "new-conversation-tab":
                    line = #"{"id":"\#(id)","ok":true,"data":{"surface":11}}"#
                default:
                    line = #"{"id":"\#(id)","ok":true,"data":{}}"#
                }
                return Data(line.utf8) + Data([0x0A])
            }
        }
    }

    nonisolated static func acpmux(_ seen: Seen) -> MockMacLink {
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
            case "session/new": return [reply(#"{"sessionId":"sess-new"}"#)]
            default: return [reply("{}")]
            }
        }
    }

    final class Hold: @unchecked Sendable { var hub: AcpmuxHub? }
    let hold = Hold()

    func connected(_ seen: Seen, answers: Bool, unanswered: Int = 0) async throws -> (LiveWorkspaceCreationBackend, Workspace) {
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        await sync.bind(try await Self.daemon(seen, answers: answers, unanswered: unanswered).openChannel(service: "daemon", args: [:]), macID: "m", owner: MockMacLink())
        let hub = AcpmuxHub()
        await hub.bind(try await Self.acpmux(seen).openChannel(service: "acpmux", args: [:]))
        hold.hub = hub
        #expect(hub.isReady)
        let workspace = try #require(sync.tree?.workspaces.first { $0.id == "wk1" })
        return (LiveWorkspaceCreationBackend(sync: sync, link: controller, acpmux: hub), workspace)
    }

    /// The Mac gives the workspace's own folder: the chat starts there, and its tab opens.
    @Test func aChatInAWorkspaceWithNoFolderStartsInTheFolderTheMacGives() async throws {
        let seen = Seen()
        let (backend, workspace) = try await connected(seen, answers: true)
        #expect(workspace.resourceID == "ws_0b8c6f3e")
        let tab = try await backend.createTab(.agent(AgentChatStart()), in: workspace)
        #expect(tab.id == "s11")
        let ask = try #require(seen.daemonLines.first { $0["operation"] as? String == "workspace.agent_start.get" })
        let params = try #require(ask["params"] as? [String: Any])
        #expect(params["workspace"] as? String == "ws_0b8c6f3e")
        #expect(params["cwd"] == nil, "the phone names no folder for the Mac to check")
        #expect(ask["idempotency_key"] == nil, "a read")
        let new = try #require(seen.acpmuxCalls.first { $0.0 == "session/new" })
        #expect(new.1["cwd"] as? String == Self.agentHome)
        #expect(seen.daemonLines.contains { $0["cmd"] as? String == "new-conversation-tab" })
    }

    /// An older Mac that gives no answer, in a workspace with no folder: the chat can't start, and
    /// the reason says what fixes it, never "open a terminal tab first".
    @Test func anOlderMacSaysToUpdateItNeverToOpenATerminalTab() async throws {
        let seen = Seen()
        let (backend, workspace) = try await connected(seen, answers: false)
        do {
            _ = try await backend.createTab(.agent(AgentChatStart()), in: workspace)
            Issue.record("a chat started with no folder on an older Mac")
        } catch let error as WorkspaceCreationError {
            #expect(error.isForPerson)
            #expect(error.message == LiveWorkspaceCreationBackend.startFolderUpdate)
            #expect(!error.message.localizedCaseInsensitiveContains("terminal"))
        }
        #expect(!seen.acpmuxCalls.contains { $0.0 == "session/new" })
    }

    /// A current Mac that is slow to answer the folder question (it went unanswered in time): the
    /// phone asks again and the chat starts in the Mac's folder, never "update cmux" (I17: a
    /// timeout read as an older Mac refused the new chat).
    @Test func aFolderQuestionTheMacLeftUnansweredIsAskedAgain() async throws {
        let seen = Seen()
        let (backend, workspace) = try await connected(seen, answers: true, unanswered: 1)
        backend.startFolderDeadline = .milliseconds(300)
        let tab = try await backend.createTab(.agent(AgentChatStart()), in: workspace)
        #expect(tab.id == "s11")
        #expect(seen.daemonLines.filter { $0["operation"] as? String == "workspace.agent_start.get" }.count == 2)
        let new = try #require(seen.acpmuxCalls.first { $0.0 == "session/new" })
        #expect(new.1["cwd"] as? String == Self.agentHome)
    }

    /// The older Mac's refusal is an answer: asked once, not again.
    @Test func anOlderMacsRefusalIsAskedOnce() async throws {
        let seen = Seen()
        let (backend, workspace) = try await connected(seen, answers: false)
        _ = try? await backend.createTab(.agent(AgentChatStart()), in: workspace)
        #expect(seen.daemonLines.filter { $0["operation"] as? String == "workspace.agent_start.get" }.count == 1)
    }

    @Test func onlyAnAbsoluteFolderInTheAnswerIsUsed() {
        #expect(LiveWorkspaceCreationBackend.startFolder(answer: ["ok": true, "result": ["cwd": "/a/b"]]) == "/a/b")
        #expect(LiveWorkspaceCreationBackend.startFolder(answer: ["ok": true, "result": ["cwd": "a/b"]]) == nil)
        #expect(LiveWorkspaceCreationBackend.startFolder(answer: ["ok": true, "result": ["kind": "agent_home"]]) == nil)
    }
}
