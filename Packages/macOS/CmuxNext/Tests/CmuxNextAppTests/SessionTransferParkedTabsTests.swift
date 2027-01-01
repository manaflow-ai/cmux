import AppKit
@testable import CmuxNextApp
import CmuxNextCompat
@testable import CmuxNextControl
@testable import CmuxNextDaemon
@testable import CmuxNextDaemonService
import CmuxNextSessionTransfer
import CmuxNextSettings
import Foundation
import Testing

/// `session.transfer.list` and a tab whose shell waits to start (`relaunch.on_show`): the list names it, as each other
/// terminal, and starts nothing. A `process-info` of such a tab starts its shell, except with `start: false`. The daemon
/// says which tabs wait: the app's tree can be older than a start.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct SessionTransferParkedTabsTests {
    @MainActor private final class World {
        let services: AppServices
        let wire: ProcessStandIn

        init(capabilities: [String] = ["batch-close-v1", "process-info-parked-v1"]) async throws {
            _ = NSApplication.shared
            wire = try ProcessStandIn(capabilities: capabilities)
            services = AppServices(environment: AppEnvironment.current([:]))
            let daemon = services.daemon, path = wire.path
            daemon.start(remote: { path }, requiredCapabilities: [])
            let deadline = ContinuousClock.now + .seconds(10)
            while daemon.connection == nil || !daemon.store.isLoaded, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(daemon.connection != nil && daemon.store.isLoaded, "the stand-in did not connect")
            daemon.store.isResyncing = true // the stand-in's own tree is empty: only `fill` gives one from here on
        }

        /// 1 runs `vim`, 2 is at its shell, 3 waits to start.
        func fill() {
            func tab(_ number: UInt64, parked: Bool = false) -> TabSnapshot {
                var tab = TabSnapshot(surface: SurfaceID(rawValue: number), tabResourceID: ResourceID(rawValue: "tab_\(number)"), title: "t\(number)", cwd: "/tmp")
                if parked { (tab.dead, tab.relaunch) = (true, TabRelaunch(cwd: "/tmp", onShow: true)) }
                return tab
            }
            services.daemon.store.apply(snapshot: DaemonTree(generation: "boot-1", workspaces: [
                WorkspaceSnapshot(id: 1, key: WorkspaceKey(rawValue: "w"), name: "w", screens: [
                    ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [tab(1), tab(2), tab(3, parked: true)])]),
                ]),
            ]))
        }

        /// The answer of `session.transfer.list`, as a taker reads it.
        func list() async throws -> CmuxNextSettings.JSONValue {
            let method = try #require(SessionTransferControl.methods(services: services).first { $0.name == "session.transfer.list" })
            guard case .async(let body) = method.body else { throw DaemonError.notConnected }
            var snapshot = ControlSnapshot()
            let tabs = try #require(services.daemon.store.workspaces.first?.screens.first?.panes.first?.tabs)
            let pane = ControlPaneInfo(id: "p", handle: "1", tabs: tabs.map { ControlTopologyMapper.tab($0) })
            snapshot.topology.workspaces = [ControlWorkspaceInfo(id: "w", handle: "1", name: "w", screens: [ControlScreenInfo(id: "s", handle: "1", panes: [pane])])]
            return try await body(ControlCall(request: ControlRequest(id: "1", method: method.name, params: [:]), snapshot: snapshot,
                                              connection: ControlConnectionID(rawValue: 1), deadline: .now + .seconds(20)))
        }

        func close() {
            services.daemon.shutdownConnection()
            wire.stop()
        }
    }

    @Test func aParkedTabIsInTheListAndIsNotStarted() async throws {
        let world = try await World(); defer { world.close() }
        world.fill()
        let list = try await world.list()
        let items = (list["sessions"]?.arrayValue ?? []).compactMap { SessionTransferItem(json: $0) }
        #expect(items.map(\.id) == ["1", "2", "3"])
        #expect(items.map(\.activity) == [.running("vim"), .idle, .idle], "no program runs in a shell that waits to start")
        #expect(world.wire.started.isEmpty, "the list started a shell")
        #expect(SessionMoveSelection.handoffRefusal(surface: "3", list: list) == nil, "a parked tab cannot move")
    }

    /// The source's own check right before it closes a moved terminal.
    @Test func theCloseAfterTheMoveOfAParkedTabStartsNothing() async throws {
        let world = try await World(); defer { world.close() }
        world.fill()
        try await world.services.sessionTransfer.complete(surfaces: ["3"], idleOnly: true)
        #expect(world.wire.started.isEmpty && world.wire.closes == 1)
        await #expect(throws: (any Error).self) { try await world.services.sessionTransfer.complete(surfaces: ["1", "3"], idleOnly: true) }
        #expect(world.wire.closes == 1, "a terminal that runs a program closed")
    }

    /// The person showed the tab just now, and the app has not read that yet: its program runs, and nothing may close it.
    @Test func aTabThatHasJustStartedIsNotIdleUnderAnOlderTree() async throws {
        let world = try await World(); defer { world.close() }
        world.fill()
        world.wire.programs[3] = "/usr/bin/make"
        let items = (try await world.list()["sessions"]?.arrayValue ?? []).compactMap { SessionTransferItem(json: $0) }
        #expect(items.map(\.activity) == [.running("vim"), .idle, .running("make")])
        await #expect(throws: (any Error).self) { try await world.services.sessionTransfer.complete(surfaces: ["3"], idleOnly: true) }
        #expect(world.wire.closes == 0, "a terminal that runs a program closed")
        // The other way round, a tab parked just now is not started either.
        world.wire.programs[2] = nil
        _ = try await world.list()
        #expect(world.wire.started.isEmpty, "the list started a shell")
    }

    /// A cmux-tui that cannot say it: a tab the tree has as parked is not asked (that starts it) and is no idle one.
    @Test func anOlderDaemonsParkedTabIsUnknown() async throws {
        let world = try await World(capabilities: ["batch-close-v1"]); defer { world.close() }
        world.fill()
        let items = (try await world.list()["sessions"]?.arrayValue ?? []).compactMap { SessionTransferItem(json: $0) }
        #expect(items.map(\.activity) == [.running("vim"), .idle, .unknown])
        await #expect(throws: (any Error).self) { try await world.services.sessionTransfer.complete(surfaces: ["3"], idleOnly: true) }
        #expect(world.wire.started.isEmpty && world.wire.closes == 0)
    }

    /// Right after a reconnect the store has the tree from before: a tab in it can be parked now, and its number another tab's.
    @Test func underTheTreeFromBeforeNothingIsAskedOrClosed() async throws {
        let world = try await World(); defer { world.close() }
        world.fill()
        let store = world.services.daemon.store, identity = try #require(store.identity)
        _ = DaemonConnectionChange.disconnected("test").apply(to: store)
        _ = DaemonConnectionChange.connected(identity, nil).apply(to: store)
        let items = (try await world.list()["sessions"]?.arrayValue ?? []).compactMap { SessionTransferItem(json: $0) }
        #expect(items.map(\.activity) == [.unknown, .unknown, .unknown])
        await #expect(throws: (any Error).self) { try await world.services.sessionTransfer.complete(surfaces: ["3"], idleOnly: true) }
        #expect(world.wire.asked.isEmpty && world.wire.closes == 0)
    }
}

/// A cmux-tui that records which terminals it is asked about: number 1 runs `vim`, 2 is at its shell, and 3 waits to start.
private nonisolated final class ProcessStandIn: @unchecked Sendable { // the state only under `lock`; the descriptor is closed once, in stop
    let path = "/tmp/cn-transfer-\(UUID().uuidString.prefix(8).lowercased()).sock"
    private let listener: Int32
    private let lock = NSLock()
    private let capabilities: [String]
    private var processes: [UInt64] = []
    private var closed = 0
    private var foreground: [UInt64: String] = [1: "/usr/bin/vim", 2: "/bin/zsh"]
    private var starts: [UInt64] = []
    /// Each started terminal's foreground executable.
    var programs: [UInt64: String] {
        get { lock.withLock { foreground } }
        set { lock.withLock { foreground = newValue } }
    }
    /// The terminals whose waiting shell a request started.
    var started: [UInt64] { lock.withLock { starts } }
    /// The terminals asked for their process, in order of their number.
    var asked: [UInt64] { lock.withLock { processes.sorted() } }
    /// The requests that close tabs.
    var closes: Int { lock.withLock { closed } }

    init(capabilities: [String]) throws {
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

    func stop() {
        close(listener)
        unlink(path)
    }

    private func answer(_ command: String, _ request: [String: Any]) -> [String: Any] {
        switch command {
        case "identify": return ["app": "cmux-tui", "protocol": 12, "generation": "boot-1", "session": "main", "capabilities": capabilities]
        case "list-agents": return ["agents": [Any]()]
        case "process-info":
            let number = (request["surface"] as? NSNumber)?.uint64Value ?? 0
            return lock.withLock {
                processes.append(number)
                if foreground[number] == nil {
                    if capabilities.contains("process-info-parked-v1"), request["start"] as? Bool == false { return ["pid": NSNull(), "parked": true] }
                    starts.append(number)
                    foreground[number] = "/bin/zsh"
                }
                return ["pid": 100, "foreground_executable": foreground[number] ?? "", "foreground_pid": 101]
            }
        case "close-tabs":
            lock.withLock { closed += 1 }
            return ["closed": request["surfaces"] ?? [UInt64](), "terminals": [Any]()]
        default: return [:]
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
                guard let request = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let command = request["cmd"] as? String,
                      let id = request["id"],
                      var reply = try? JSONSerialization.data(withJSONObject: ["id": id, "ok": true, "data": answer(command, request)]) else { continue }
                reply.append(0x0A)
                _ = reply.withUnsafeBytes { send(client, $0.baseAddress, reply.count, 0) }
            }
        }
    }
}
