@testable import CmuxNextAgentPane
import Testing

/// All Chats row actions currently use this Mac's index and opener. A remote or
/// closed page must never send an old row key to those local callbacks.
@MainActor @Suite(.serialized)
struct LocalChatActionScopeTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static let key = "codex:shared-id"

    private static func rowActions(_ model: AgentPaneModel, accepted: Bool) async {
        var opened: [String] = []
        model.onOpenChat = { opened.append("open:" + $0) }
        model.onOpenChatInTerminal = { opened.append("terminal:" + $0) }
        model.onWatchChat = { opened.append("watch:" + $0) }
        let requests: [AgentPaneRequest] = [
            .openChat(key), .openChatInTerminal(key), .watchChat(key),
        ]
        for request in requests {
            let reply = await model.respond(to: request)
            #expect((reply["ok"] as? Bool) == accepted)
        }
        #expect(opened == (accepted ? ["open:" + key, "terminal:" + key, "watch:" + key] : []))
    }

    @Test func aLocalPageCanOpenAllThreeWays() async {
        await Self.rowActions(AgentPaneModel(host: NoHost()), accepted: true)
    }

    @Test func aRemotePageOrClosedPageCannotOpenALocalRow() async {
        let remote = AgentPaneModel(host: NoHost())
        remote.remoteChat = true
        await Self.rowActions(remote, accepted: false)

        let closed = AgentPaneModel(host: NoHost())
        closed.pageClosed = true
        await Self.rowActions(closed, accepted: false)
    }

    @Test func remoteContextBeforeItsHandshakeCannotOpenALocalRow() async {
        let model = AgentPaneModel(host: NoHost())
        var page = AgentPaneNewTab(kind: .agent)
        page.startsRemote = true
        model.becomeNewTab(page)
        await Self.rowActions(model, accepted: false)
    }

    @Test func remoteWireBeforeItsHandshakeCannotOpenALocalRow() async throws {
        let model = AgentPaneModel(host: NoHost())
        let wire = AgentPaneRelayedAllowTests.RemoteWire()
        let id = try await model.transport.open(.remote(AgentPaneRemoteRoute(machine: "host") { wire }))
        defer { model.transport.close(connection: id) }
        #expect(!model.remoteChat && model.transport.remoteWire)
        await Self.rowActions(model, accepted: false)
    }

    @Test func localResumeStillOpensItsResolvedChat() async {
        let model = AgentPaneModel(host: NoHost())
        model.transport.acpmuxSocket = "/fixture/acpmux.sock"
        var opened: [String] = []
        model.onOpenChat = { opened.append($0) }
        let status = await model.resumeChat("shared-id") { path, ref in
            #expect(path == "/fixture/acpmux.sock" && ref == "shared-id")
            return .success(Self.key)
        }
        #expect(status == .opened)
        #expect(opened == [Self.key])
    }

    /// `/resume <id>` takes the tab it was typed in; it opened a new workspace, as a row of All chats does.
    @Test func resumeTakesThisChatsTabNotTheOpenChatPath() async {
        let model = AgentPaneModel(host: NoHost())
        model.transport.acpmuxSocket = "/fixture/acpmux.sock"
        var opened: [String] = [], resumed: [String] = []
        model.onOpenChat = { opened.append($0) }
        model.onResumeChat = { resumed.append($0) }
        #expect(await model.resumeChat("shared-id") { _, _ in .success(Self.key) } == .opened)
        #expect(resumed == [Self.key] && opened.isEmpty)
    }

    @Test(arguments: ["remote", "closed", "socket changed"])
    func aResumeReplyCannotOutliveItsLocalContext(change: String) async {
        let model = AgentPaneModel(host: NoHost())
        model.transport.acpmuxSocket = "/fixture/acpmux.sock"
        var opened: [String] = []
        model.onOpenChat = { opened.append($0) }
        let status = await model.resumeChat("shared-id") { _, _ in
            switch change {
            case "remote": model.remoteChat = true
            case "closed": model.pageClosed = true
            default: model.transport.acpmuxSocket = "/other/acpmux.sock"
            }
            return .success(Self.key)
        }
        #expect(status == .unavailable)
        #expect(opened.isEmpty)
    }
}
