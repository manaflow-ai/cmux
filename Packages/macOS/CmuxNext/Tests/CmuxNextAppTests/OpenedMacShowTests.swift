import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextDaemonService
import CmuxNextRemote
import CmuxNextServer
import CmuxNextTabs
import Foundation
import CmuxNextCompat
import Testing

/// To show a chat or a terminal of another of the person's Macs that is open here starts nothing on that Mac.
/// The stand-in is an older cmux: it takes every attach as an open.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct OpenedMacShowTests {
    nonisolated static let session = "0a1b2c3d-0000-4000-8000-000000000001"
    /// The chats the stand-in lists.
    nonisolated static let sessions = [session] + (2...3).map { "0a1b2c3d-0000-4000-8000-00000000000\($0)" }
    private static let registry = "11111111-2222-3333-4444-555555555555"

    /// This app with one other machine connected: another of the person's Macs (`opened`), or a machine it runs itself.
    @MainActor final class World {
        let services: AppServices
        let machine: DaemonService
        let wire: ShownMacStandIn

        init(opened: Bool, capabilities: [String] = []) async throws {
            _ = NSApplication.shared
            wire = try ShownMacStandIn(registry: OpenedMacShowTests.registry, capabilities: capabilities)
            services = AppServices(environment: AppEnvironment.current([:]))
            let unused = URL(fileURLWithPath: "/private/tmp/cn-opened-mac-unused")
            if opened {
                let reach = try ServerReach.signedInMachine(.init(peer: "peer-studio", machine: "m_studio", account: ServerReach.accountDigest("u")), name: "Studio")
                let mac = ServerMachineSession(reach: reach, binary: nil, paths: .init(root: unused), environment: { [:] }, localIdentity: { nil },
                                               mainWork: services.mainWork)
                services.machines.add(mac)
                machine = mac.daemon
            } else {
                let host = try SSHHost(destination: SSHDestination(parsing: "test@shows.invalid")).named("Box")
                let box = SSHMachineSession(host: host, binary: URL(fileURLWithPath: "/usr/bin/false"), paths: .init(root: unused), environment: { [:] },
                                            mainWork: services.mainWork)
                services.machines.add(box)
                machine = box.daemon
            }
            let path = wire.path, machine = machine
            machine.start(remote: { path }, requiredCapabilities: [])
            try await Self.until { machine.connection != nil && machine.store.isLoaded }
            try #require(machine.connection != nil && machine.store.isLoaded, "the other machine did not connect")
            services.agentTabs.machineLink.use = { _ in .up } // the stand-in has no link of its own to bring back
        }

        func fill(_ tab: TabSnapshot) throws -> TabModel { try #require(fill([tab]).first) }

        @discardableResult func fill(_ tabs: [TabSnapshot], generation: DaemonGeneration = "boot-1") -> [TabModel] {
            machine.store.apply(snapshot: DaemonTree(generation: generation, workspaces: [
                WorkspaceSnapshot(id: 1, key: WorkspaceKey(rawValue: "w"), name: "w",
                                  screens: [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: tabs)])]),
            ]))
            return machine.store.workspaces.first?.screens.first?.panes.first?.tabs ?? []
        }

        /// The link to that Mac is back, and its new tree is still on the way: the store shows the tree from before.
        /// `restarted`: as another run of its cmux, which gives its numbers anew.
        func reconnect(restarted: DaemonGeneration? = nil) throws {
            var identity = try #require(machine.store.identity)
            if let restarted { (identity.generation, wire.generation) = (restarted, restarted.rawValue) }
            _ = DaemonConnectionChange.disconnected("test").apply(to: machine.store)
            _ = DaemonConnectionChange.connected(identity, nil).apply(to: machine.store)
            machine.store.isResyncing = true // as while the new tree is asked for: the stand-in's own tree is empty
        }

        /// One connection of the chat's page, which attaches as the page does; its answer.
        func showChat() async throws -> String { try await showChat(fill(OpenedMacShowTests.chat())) }

        func showChat(_ tab: TabModel) async throws -> String {
            try await connect(route(of: tab), session: try #require(tab.agentSession?.session))
        }

        /// What the page of `tab` makes its connections with: it keeps it over a reconnect.
        func route(of tab: TabModel) async throws -> AgentPaneRemoteRoute {
            let host = try #require(services.agentTabs.remoteHostScoped(AgentTabKey(machine: machine.machineID, key: tab.id)))
            return try #require(try await host.handshake(sessionId: tab.agentSession?.session).connection?.remote)
        }

        func connect(_ route: AgentPaneRemoteRoute, session: String) async throws -> String {
            try await ask(route, [("_acpmux/attach", #"{"sessionId":"\#(session)"}"#)])
        }

        /// What one connection of the page gets for `calls`, one after the other: the last answer.
        func ask(_ route: AgentPaneRemoteRoute, _ calls: [(method: String, params: String)]) async throws -> String {
            let page = route.makeWire()
            defer { page.cancel(code: 1000, reason: "") }
            let answers = Mutex<[String]>([]), ended = Mutex(false)
            try await page.open(onFrame: { frame in answers.withLock { $0.append(frame) } }, onClose: { _, _ in ended.withLock { $0 = true } })
            var last = ""
            for (index, call) in calls.enumerated() {
                page.send(#"{"jsonrpc":"2.0","id":\#(index + 1),"method":"\#(call.method)","params":\#(call.params)}"#) { _ in }
                let answer = { answers.withLock { $0.first { $0.contains(#""id":\#(index + 1)"#) } } ?? (ended.withLock { $0 } ? #"{"error":"closed"}"# : nil) }
                try await Self.until { answer() != nil }
                last = try #require(answer(), "the page got no answer to \(call.method)")
            }
            return last
        }

        func close() {
            for key in ["tab_shell", "tab_chat", OpenedMacReconnectTests.linkedTab] { services.cache.release(key) }
            machine.shutdownConnection()
            wire.stop()
        }

        static func until(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        }
    }

    /// The chat tab number `index`: 0 shows ``session``, each other one a session of its own.
    static func chat(_ index: Int = 0) -> TabSnapshot { chat(index, host: "registry:\(registry)", number: UInt64(index + 1)) }

    /// `host`: `registry:` for a chat opened from here, `install:` for one opened on that Mac.
    static func chat(_ index: Int, host: String, number: UInt64) -> TabSnapshot {
        var chat = TabSnapshot(surface: SurfaceID(rawValue: number), tabResourceID: ResourceID(rawValue: index == 0 ? "tab_chat" : "tab_chat\(index)"), kind: .conversation, cwd: nil)
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: host, hostName: "Studio", session: sessions[index], harness: "claude"))
        return chat
    }

    static var parkedShell: TabSnapshot {
        var tab = TabSnapshot(surface: 1, tabResourceID: "tab_shell", terminalResourceID: "term_shell", title: "shell")
        (tab.dead, tab.relaunch) = (true, TabRelaunch(cwd: "/tmp", onShow: true))
        return tab
    }

    /// An attach starts a parked shell (`claude --resume` too). Any other machine keeps the lazy start.
    @Test(arguments: [true, false]) func aParkedTerminalOfAnotherMacIsNotStartedByAView(opened: Bool) async throws {
        let world = try await World(opened: opened); defer { world.close() }
        let tab = try world.fill(Self.parkedShell)
        let entry = world.services.cache.terminal(for: tab, daemon: world.machine)
        entry.io.reconnect()
        if !opened { try await World.until { world.wire.count("attach-surface") > 0 } }
        try await Task.sleep(for: .milliseconds(1200))
        #expect((world.wire.count("attach-surface") == 0) == opened)
    }

    /// An attach starts a sleeping agent. The chat's page gets no attach through, by hand or at a reconnect.
    @Test func aSleepingChatOfAnotherMacIsNotStartedByAView() async throws {
        let world = try await World(opened: true); defer { world.close() }
        for _ in 0..<2 {
            let answer = try await world.showChat()
            #expect(answer.contains(#""error""#))
            #expect(world.wire.count("agent-session-attach") == 0, "showing the chat started its agent")
        }
        #expect(world.wire.count("agent-session-view") == 0 && world.wire.count("agent-session-typing") == 0)
    }

    /// Many chats run there all day: one whose agent runs, with nothing held, opens with no click. Each connection reads anew.
    @Test func aRunningChatOfAnotherMacOpensAtOnce() async throws {
        let world = try await World(opened: true); defer { world.close() }
        world.wire.status = "ready"
        _ = try await world.showChat()
        #expect(world.wire.count("agent-session-attach") == 1)
        world.wire.status = "idle" // it fell asleep before the reconnect
        _ = try await world.showChat()
        #expect(world.wire.count("agent-session-attach") == 1, "the reconnect used the state from before")
    }

    @Test func aChatOnAnyOtherMachineOpensAsBefore() async throws {
        let world = try await World(opened: false); defer { world.close() }
        _ = try await world.showChat()
        #expect(world.wire.count("agent-session-attach") == 1)
        #expect(world.wire.count("mobile-chat-sessions") == 0)
    }
}

/// An older cmux on the other Mac, unless `capabilities` names more: it lists one chat, with ``status``, and records each request.
nonisolated final class ShownMacStandIn: @unchecked Sendable { // the state only under `lock`; the descriptor is closed once, in stop
    let path = "/tmp/cn-shows-\(UUID().uuidString.prefix(8).lowercased()).sock"
    private let listener: Int32
    private let registry: String
    private let capabilities: [String]
    private let lock = NSLock()
    private var seen: [String] = []
    private var listed = "idle"
    private var views: [Int32] = []
    private var run = "boot-1"
    private var chats: [UInt64: String] = [:]
    private var shown: [String] = []
    private var trusts: [String] = []
    /// acpmux's status of the chat.
    var status: String {
        get { lock.withLock { listed } }
        set { lock.withLock { listed = newValue } }
    }

    /// The run of its cmux.
    var generation: String {
        get { lock.withLock { run } }
        set { lock.withLock { run = newValue } }
    }
    /// The chat of each tab number, where it is not ``OpenedMacShowTests/sessions`` in order.
    var numbers: [UInt64: String] {
        get { lock.withLock { chats } }
        set { lock.withLock { chats = newValue } }
    }
    /// The chats that got an attach.
    var attached: [String] { lock.withLock { shown } }
    /// The chats whose tab got a folder trust call.
    var trusted: [String] { lock.withLock { trusts } }

    init(registry: String, capabilities: [String] = []) throws {
        self.registry = registry
        self.capabilities = capabilities
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = path
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
            buffer[path.utf8.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(listener, 8) == 0 else { throw POSIXError(.EADDRINUSE) }
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { return }
                Thread.detachNewThread { self.serve(client) }
            }
        }
    }

    func count(_ command: String) -> Int { lock.withLock { seen.filter { $0 == command }.count } }

    /// Ends each connection a terminal's view attached on.
    func dropViews() { for view in lock.withLock({ defer { views = [] }; return views }) { shutdown(view, SHUT_RDWR) } }

    func stop() {
        close(listener)
        unlink(path)
    }

    private func chat(of request: [String: Any]) -> String {
        let number = (request["surface"] as? NSNumber)?.uint64Value ?? 0, listed = OpenedMacShowTests.sessions
        return numbers[number] ?? (1...listed.count ~= Int(number) ? listed[Int(number) - 1] : "none")
    }

    private func answer(_ command: String, _ request: [String: Any]) -> Any {
        switch command {
        case "identify":
            return ["app": "cmux-tui", "protocol": 12, "generation": generation, "session": "main", "registry_id": registry,
                    "launch_snapshot_path": "/Users/sam/Library/Application Support/cmux/launch.json",
                    "capabilities": ["agent-session-attach-v1", "agent-session-tabs-v1", "agent-session-presence-v1", "cloud_chat_relay.v1", "tab-restart-v1"] + capabilities] as [String: Any]
        case "list-agents": return ["agents": [Any]()] // a bad answer makes the store load the stand-in's empty tree again
        case "mobile-chat-sessions":
            let rows = request["status"] as? String == status ? OpenedMacShowTests.sessions.map { ["id": $0, "title": "c", "state": status] } : []
            return ["sessions": rows, "next_cursor": NSNull()] as [String: Any]
        case "chat.list": return OpenedMacShowTests.sessions.map { ["id": $0, "cwd": "/Users/sam/fun/project", "updated_ms": 5] as [String: Any] }
        case "git.status": return ["root": "/Users/sam/fun/project"]
        case "agent-session-attach":
            let chat = chat(of: request)
            lock.withLock { shown.append(chat) }
            return ["session": ["sessionId": chat], "events": [Any](), "hasMore": false, "lastSeq": 0] as [String: Any]
        case "agent-session-start": return ["session": chat(of: request)]
        case "agent-session-trust":
            let chat = chat(of: request)
            lock.withLock { trusts.append(chat) }
            return ["level": "trusted"]
        case "attach-surface": return request["start"] as? Bool == false ? ["parked": true, "screen": "$ make\ndone"] : [String: Any]()
        default: return [String: Any]()
        }
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        var noSignal: Int32 = 1
        _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = recv(client, &chunk, chunk.count, 0)
            guard count > 0 else { return }
            buffer += Data(chunk[0..<count])
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                guard let request = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let command = (request["cmd"] ?? request["operation"]) as? String else { continue }
                lock.withLock { seen.append(command); if command == "attach-surface" { views.append(client) } }
                let field = request["cmd"] == nil ? "result" : "data"
                guard let id = request["id"], var reply = try? JSONSerialization.data(withJSONObject: ["id": id, "ok": true, field: answer(command, request)]) else { continue }
                reply.append(0x0A)
                _ = reply.withUnsafeBytes { send(client, $0.baseAddress, reply.count, 0) }
            }
        }
    }
}
