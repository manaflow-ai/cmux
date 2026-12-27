import AppKit
@testable import CmuxNextApp
@testable import CmuxNextBrowser
import CmuxNextBrowserTabs
@testable import CmuxNextDaemon
@testable import CmuxNextDaemonService
import CmuxNextRemote
import CmuxNextServer
@testable import CmuxNextTerminal
import Foundation
import Testing

/// What this Mac sends by itself to another of the person's Macs that is open here: nothing. What the person asks for
/// goes there once. The same tab on any other machine keeps its automatic writes.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct OpenedMacWritesTests {
    private static let session = "11111111-2222-3333-4444-555555555555"
    private static let listed = RemoteTerminalRef(sessionID: session, terminalID: .init(rawValue: String(repeating: "a", count: 32)), sessionName: "Studio")
    private static let unlisted = RemoteTerminalRef(sessionID: session, terminalID: .init(rawValue: String(repeating: "b", count: 32)), sessionName: "Studio")

    /// This app with one other machine connected: another of the person's Macs (`opened`), or a machine it runs itself.
    @MainActor private final class World {
        let services: AppServices
        let machine: DaemonService
        let wire: RecordingCmux

        init(opened: Bool) async throws {
            _ = NSApplication.shared
            wire = try RecordingCmux(session: OpenedMacWritesTests.session)
            services = AppServices(environment: AppEnvironment.current([:]))
            let unused = URL(fileURLWithPath: "/private/tmp/cn-opened-mac-unused")
            if opened {
                let reach = try ServerReach.signedInMachine(.init(peer: "peer-studio", machine: "m_studio", account: ServerReach.accountDigest("u")), name: "Studio")
                let mac = ServerMachineSession(reach: reach, binary: nil, paths: .init(root: unused), environment: { [:] }, localIdentity: { nil },
                                               mainWork: services.mainWork)
                services.machines.add(mac)
                machine = mac.daemon
            } else {
                let host = try SSHHost(destination: SSHDestination(parsing: "test@writes.invalid")).named("Box")
                let box = SSHMachineSession(host: host, binary: URL(fileURLWithPath: "/usr/bin/false"), paths: .init(root: unused), environment: { [:] },
                                            mainWork: services.mainWork)
                services.machines.add(box)
                machine = box.daemon
            }
            #expect(machine.takesAutomaticChanges == !opened)
            let path = wire.path, machine = machine
            machine.start(remote: { path }, requiredCapabilities: [])
            try await Self.until { machine.connection != nil && machine.store.isLoaded }
            try #require(machine.connection != nil && machine.store.isLoaded, "the other machine did not connect")
        }

        func fill(_ daemon: DaemonService, _ tabs: [TabSnapshot]) throws -> [TabModel] {
            let pane = PaneSnapshot(id: 1, tabs: tabs)
            daemon.store.apply(snapshot: DaemonTree(generation: "boot-1", workspaces: [
                WorkspaceSnapshot(id: 1, key: WorkspaceKey(rawValue: "w"), name: "w", screens: [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])]),
            ]))
            return try #require(daemon.store.workspaces.first?.screens.first?.panes.first?.tabs)
        }

        func close() {
            for key in Array(services.cache.browsers.keys) { services.cache.release(key) }
            machine.shutdownConnection()
            wire.stop()
        }

        static func until(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        }
    }

    /// Long enough for a request, and for the first automatic check of a page that is not ready (1.3 s at most).
    private static func settle() async throws { try await Task.sleep(for: .milliseconds(1600)) }

    // MARK: Browser tabs that run on the machine

    /// A shown or restored record starts no browser there; the notice's Load Page is the person's.
    @Test(arguments: [false, true]) func aBrowserTabOnAnotherMacStartsWhenThePersonAsks(recordIsHere: Bool) async throws {
        let world = try await World(opened: true); defer { world.close() }
        let record = MachineBrowserRecord(machine: world.machine.machineID, initialURL: URL(string: "https://example.com/"))
        let tab = try #require(try world.fill(recordIsHere ? world.services.daemon : world.machine, [
            TabSnapshot(surface: 1, tabResourceID: "tab_page", kind: .browser, url: record.url.absoluteString, browserRenderer: "frontend", browserEngine: "webkit"),
        ]).first)
        let entry = try #require(world.services.cache.browser(for: tab))
        let page = try #require(entry.tab as? MachineBrowserPageTab)
        try await Self.settle()
        #expect(world.wire.count("browser-runtime-start") == 0, "a shown tab started a browser on the other Mac")
        page.setContentVisible(false)
        page.setContentVisible(true)
        page.load(record.url) // the record changed on that Mac
        try await Self.settle()
        #expect(world.wire.count("browser-runtime-start") == 0, "an automatic check started a browser on the other Mac")

        page.setContentVisible(false) // no check after the person's start
        let before = world.wire.count("browser-runtime-start")
        #expect(entry.state.noticeText == JoinedMachine.pageWaits("Studio"))
        let load = try #require(entry.state.notice?.action?.run, "the page offers no Load Page")
        load()
        try await World.until { world.wire.count("browser-runtime-start") > before }
        try await Self.settle()
        #expect(world.wire.count("browser-runtime-start") == before + 1)
    }

    @Test func openOnTheOtherMacStartsOneBrowser() async throws {
        let world = try await World(opened: true); defer { world.close() }
        let tab = try #require(try world.fill(world.machine, [
            TabSnapshot(surface: 1, tabResourceID: "tab_page", kind: .browser, url: "https://example.com/", browserRenderer: "frontend", browserEngine: "webkit"),
        ]).first)
        #expect(world.services.openTabOnMachine(key: tab.id))
        world.services.cache.existingBrowser(tab.id)?.tab.setContentVisible(false)
        try await World.until { world.wire.count("browser-runtime-start") > 0 }
        try await Self.settle()
        #expect(world.wire.count("browser-runtime-start") == 1)
        #expect(world.services.cache.browserTabs.wasOpenedHere(tab), "the tab waits again when its page is made again")
    }

    @Test func aBrowserTabOnAnyOtherMachineStartsWhenShown() async throws {
        let world = try await World(opened: false); defer { world.close() }
        let record = MachineBrowserRecord(machine: world.machine.machineID, initialURL: nil)
        let tab = try #require(try world.fill(world.machine, [
            TabSnapshot(surface: 1, tabResourceID: "tab_page", kind: .browser, url: record.url.absoluteString, browserRenderer: "frontend", browserEngine: "webkit"),
        ]).first)
        let entry = try #require(world.services.cache.browser(for: tab))
        entry.tab.setContentVisible(false)
        try await World.until { world.wire.count("browser-runtime-start") > 0 }
        #expect(world.wire.count("browser-runtime-start") == 1)
        #expect(entry.state.noticeText == nil)
    }

    // MARK: Terminals of the machine in another layout

    /// A tab here on a terminal its machine's tree does not name: only a machine this app may change is asked to keep it.
    @Test(arguments: [true, false]) func aTerminalOfAnotherMacIsNotKeptFromHere(opened: Bool) async throws {
        let world = try await World(opened: opened); defer { world.close() }
        let terminals = world.services.remoteTerminals
        let tab = try #require(try world.fill(world.services.daemon, [
            TabSnapshot(surface: 1, tabResourceID: "tab_view", kind: .remoteTerminal, title: "shell", remote: Self.unlisted),
        ]).first)
        guard case .placeholder = terminals.content(for: tab, home: world.services.daemon) else {
            Issue.record("a terminal nobody named is shown")
            return
        }
        if !opened { try await World.until { world.wire.count("set-terminal-keep") > 0 } }
        try await Self.settle()
        #expect(world.wire.count("set-terminal-keep") == (opened ? 0 : 1))
        #expect(world.wire.count("close-terminal") == 0)
        guard opened else { return }
        terminals.viewClosed(tab) // the person closes it
        try await World.until { world.wire.count("close-terminal") > 0 }
        try await Self.settle()
        #expect(world.wire.count("close-terminal") == 1 && world.wire.count("set-terminal-keep") == 0)
    }

    /// The saved screen of such a tab says where the terminal is and offers Connect: one click asks once and shows it.
    @Test func connectShowsATerminalTheOtherMacDoesNotName() async throws {
        let world = try await World(opened: true); defer { world.close() }
        let terminals = world.services.remoteTerminals
        let tab = try #require(try world.fill(world.services.daemon, [
            TabSnapshot(surface: 1, tabResourceID: "tab_view", kind: .remoteTerminal, title: "shell", remote: Self.unlisted),
        ]).first)
        guard case .placeholder = terminals.content(for: tab, home: world.services.daemon) else {
            Issue.record("a terminal nobody named is shown")
            return
        }
        let page = try #require(terminals.existingPlaceholder(tab.id))
        #expect(page.statusText.contains("This terminal is on"))
        let buttons = page.subviews.flatMap { [$0] + $0.subviews }.compactMap { $0 as? NSButton }
        let connect = try #require(buttons.first { !$0.isHidden && $0.title == RemoteStrings.placeholderConnect }, "no Connect")
        connect.performClick(nil)
        try await World.until { world.wire.count("set-terminal-keep") > 0 }
        try await Self.settle()
        #expect(world.wire.count("set-terminal-keep") == 1)
        guard case .terminal = terminals.content(for: tab, home: world.services.daemon) else {
            Issue.record("the terminal is not shown after Connect")
            return
        }
    }

    /// A tab in the machine's own layout: its title and last screen are that machine's to record.
    @Test(arguments: [true, false]) func aTabOfAnotherMacKeepsItsOwnTitleAndScreen(opened: Bool) async throws {
        let world = try await World(opened: opened); defer { world.close() }
        let terminals = world.services.remoteTerminals
        let tabs = try world.fill(world.machine, [
            TabSnapshot(surface: 1, tabResourceID: "tab_view", kind: .remoteTerminal, title: "shell", remote: Self.listed),
            TabSnapshot(surface: 2, tabResourceID: "tab_shell", terminalID: Self.listed.terminalID, terminalResourceID: "term_shell", title: "shell"),
        ])
        let tab = try #require(tabs.first)
        guard case .terminal(let entry) = terminals.content(for: tab, home: world.machine) else {
            Issue.record("the terminal its tree names is not shown")
            return
        }
        entry.session.model.title = "build"
        if !opened { try await World.until { world.wire.count("update-remote-terminal-tab") > 0 } }
        try await Self.settle()
        #expect(world.wire.count("update-remote-terminal-tab") == (opened ? 0 : 1), "the title")

        let surface = entry.session.surfaceView
        try #require(surface.lane, "libghostty created no surface").processOutput(Data("last-screen\r\n".utf8))
        try await World.until { surface.viewportText()?.contains("last-screen") == true }
        try #require(surface.viewportText()?.contains("last-screen") == true)
        await terminals.saveSnapshots()
        #expect(world.wire.count("update-remote-terminal-tab", with: "snapshot") == (opened ? 0 : 1), "the last screen")
        #expect(world.wire.count("set-terminal-keep") == 0, "its tree names the terminal")
    }
}

/// A socket that stands in for the other machine's cmux: it answers requests with an empty result (a keep names its terminal) and keeps each one.
private nonisolated final class RecordingCmux: @unchecked Sendable { // `seen` only under `lock`; the descriptor is closed once, in stop
    let path = "/tmp/cn-writes-\(UUID().uuidString.prefix(8).lowercased()).sock"
    private let listener: Int32
    private let session: String
    private let lock = NSLock()
    private var seen: [[String: Any]] = []

    init(session: String) throws {
        self.session = session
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

    /// How many requests of `command` came, counting only those with `field` when it is given.
    func count(_ command: String, with field: String? = nil) -> Int {
        lock.withLock { seen.filter { $0["cmd"] as? String == command && (field == nil || $0[field ?? ""] != nil) }.count }
    }

    func stop() {
        close(listener)
        unlink(path)
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        var noSignal: Int32 = 1
        _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        let identity: [String: Any] = [
            "app": "cmux-tui", "protocol": 12, "generation": "boot-1", "session": "main", "registry_id": session,
            "capabilities": ["terminal-reap-v1", "remote-terminal-tabs-v1", "loopback-forward-v1", "browser-runtime-v1"],
        ]
        let kept: [String: Any] = ["surface": 7, "keep": true, "terminal_id": String(repeating: "b", count: 32), "terminal_resource_id": "term_kept"]
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = recv(client, &chunk, chunk.count, 0)
            guard count > 0 else { return }
            buffer += Data(chunk[0..<count])
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                guard let request = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let command = request["cmd"] as? String else { continue }
                lock.withLock { seen.append(request) }
                guard let id = request["id"],
                      var reply = try? JSONSerialization.data(withJSONObject: ["id": id, "ok": true, "data": command == "identify" ? identity : command == "set-terminal-keep" ? kept : [:]])
                else { continue }
                reply.append(0x0A)
                _ = reply.withUnsafeBytes { send(client, $0.baseAddress, reply.count, 0) }
            }
        }
    }
}
