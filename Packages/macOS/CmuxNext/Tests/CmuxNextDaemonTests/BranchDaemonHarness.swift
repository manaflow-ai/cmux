import Foundation
import Testing
@testable import CmuxNextDaemon

/// One isolated daemon (own session and state dir) from the branch binary,
/// with a connection and a store mirroring it.
struct BranchDaemonHarness {
    let root: URL
    let session: String
    let endpoint: DaemonEndpoint
    let identity: DaemonIdentity
    let connection: DaemonConnection
    let store: DaemonStore
    private let storeTask: Task<Void, Never>

    /// A daemon environment on the per-terminal host model
    /// (`CMUX_TUI_TERMINAL_HOST_MODEL=hosts`): one `__terminal-host` child per
    /// terminal. Since #54418 macOS runs every terminal on the install's one
    /// holder, which starts no host, so suites that count or end hosts
    /// (TerminalHosts) opt in to the model they test.
    static func perTerminalHostsEnvironment() -> [String: String] {
        var environment = LoginEnvironment.shared.daemonEnvironment(
            login: nil, base: ProcessInfo.processInfo.environment, overrides: [:])
        environment["CMUX_TUI_TERMINAL_HOST_MODEL"] = "hosts"
        return environment
    }

    static func start(
        daemonEnvironment: [String: String]? = nil,
        terminalEnvironment: (@Sendable () async -> [String: String])? = nil,
        sessionEvents: Bool = false,
        terminalReapGraceSeconds: UInt32? = nil,
        installKey: FrontendInstallKey? = nil
    ) async throws -> BranchDaemonHarness {
        let binary = try #require(RealBinary.url)
        let id = UUID().uuidString.prefix(8).lowercased()
        let root = URL(fileURLWithPath: "/tmp/cnd-bd-\(id)")
        let session = "cnd-bd-\(id)"
        let base = ProcessInfo.processInfo.environment
        let environment = daemonEnvironment ?? LoginEnvironment.shared.daemonEnvironment(login: nil, base: base, overrides: [:])
        var configuration = DaemonLauncher.Configuration(binary: binary, session: session,
                                                         stateDirectory: root.appendingPathComponent("state"), installKey: installKey)
        // The owner ends with this test process, also when it crashes or a CI job is cancelled before `stop()`.
        if RealBinary.isBranchBuild { configuration.exitWithProcess = ProcessInfo.processInfo.processIdentifier }
        if let terminalReapGraceSeconds { configuration.terminalReapGraceSeconds = terminalReapGraceSeconds }
        let launcher = DaemonLauncher(configuration: configuration, environment: { environment })
        let ensured = try await launcher.ensure()
        var connectionConfiguration = Self.configuration(terminalEnvironment: terminalEnvironment, sessionEvents: sessionEvents)
        if let installKey { connectionConfiguration.clientHello = .init(installKey: installKey) }
        let connection = DaemonConnection(
            configuration: connectionConfiguration,
            endpointProvider: launcher.endpointProvider)
        let identity = try await connection.start()
        let store = await DaemonStore()
        let storeTask = Task { await store.run(connection: connection) }
        return BranchDaemonHarness(root: root, session: session, endpoint: ensured.endpoint, identity: identity,
                                   connection: connection, store: store, storeTask: storeTask)
    }

    /// The live daemon's connection without client deadlines: each request
    /// waits for the daemon's own reply, and create-terminal answers once its
    /// host is up (the event these suites need). A loaded host (32 suite
    /// processes) missed the product's 5 s terminal start bound in three
    /// suites of one shard at once, and a longer bound only moves that line.
    /// These suites do not test the deadlines (DeadlineTests does); a hang
    /// stops at each suite's `.timeLimit`.
    static func configuration(terminalEnvironment: (@Sendable () async -> [String: String])? = nil,
                              sessionEvents: Bool = false) -> DaemonConnection.Configuration {
        DaemonConnection.Configuration(requestTimeout: nil, snapshotTimeout: nil,
                                       terminalEnvironment: terminalEnvironment, sessionEvents: sessionEvents)
    }

    func stop() async {
        storeTask.cancel()
        await Self.shutDown(connection)
        try? FileManager.default.removeItem(at: root)
    }

    /// Ends the daemon and every terminal it owns, detached ones included,
    /// and checks that no terminal host (one PTY each; the Mac allows 511)
    /// outlives it. Daemons with `terminal-reap-v1` end them all in
    /// `shutdown-daemon end_terminals`; older ones get `close-terminal` for
    /// each terminal still in a tab (detached terminals then leak).
    static func shutDown(_ connection: DaemonConnection) async {
        guard let identity = await connection.identity else { return await connection.close() }
        let hosts = TerminalHosts.of(daemon: identity.pid)
        if identity.supports(DaemonCapability.terminalReap.rawValue) {
            // Stop reconnecting first: on the daemon's EOF the connection
            // would run `server ensure` and start a fresh daemon that outlives
            // the test. The end-terminals shutdown uses its own socket.
            await connection.close()
            do {
                let reply = try await connection.shutdownDaemon(endTerminals: true)
                #expect(reply.accepted == true)
            } catch {
                Issue.record("shutdown-daemon end_terminals failed: \(error)")
            }
            let leaked = await TerminalHosts.awaitExit(hosts)
            #expect(leaked.isEmpty, "terminal hosts outlived shutdown-daemon end_terminals: \(leaked)")
            let daemon = await TerminalHosts.awaitExit([identity.pid])
            #expect(daemon.isEmpty, "the daemon outlived shutdown-daemon")
        } else {
            if let tree = try? await connection.listWorkspaces() {
                for tab in tree.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs) {
                    guard let terminal = tab.terminalID else { continue }
                    _ = try? await connection.closeTerminal(terminal, incarnation: tab.terminalIncarnation)
                }
            }
            _ = try? await connection.shutdownDaemon()
            await connection.close()
        }
    }

    /// Runs `body`, then stops the daemon whether or not it threw.
    static func with(
        daemonEnvironment: [String: String]? = nil,
        terminalEnvironment: (@Sendable () async -> [String: String])? = nil,
        sessionEvents: Bool = false,
        terminalReapGraceSeconds: UInt32? = nil,
        installKey: FrontendInstallKey? = nil,
        _ body: (BranchDaemonHarness) async throws -> Void
    ) async throws {
        let harness = try await start(daemonEnvironment: daemonEnvironment, terminalEnvironment: terminalEnvironment,
                                      sessionEvents: sessionEvents, terminalReapGraceSeconds: terminalReapGraceSeconds,
                                      installKey: installKey)
        do {
            try await body(harness)
        } catch {
            await harness.stop()
            throw error
        }
        await harness.stop()
    }

    /// A workspace with one terminal; returns its key, pane, and surface.
    func workspaceWithTerminal(_ name: String) async throws -> (key: WorkspaceKey, pane: PaneID, surface: SurfaceID) {
        let workspace = try await connection.createWorkspace(name: name)
        let terminal = try await connection.createTerminal(in: workspace.key, cwd: root.path, size: CellSize(cols: 120, rows: 30))
        let surface = try #require(terminal.surface)
        let pane = try #require(terminal.pane)
        return (workspace.key, pane, surface)
    }

    /// The current tree straight from the daemon.
    func tree() async throws -> DaemonTree { try await connection.listWorkspaces() }

    func tab(_ surface: SurfaceID) async throws -> TabSnapshot? {
        try await tree().workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).first { $0.surface == surface }
    }

    func pane(of surface: SurfaceID) async throws -> PaneSnapshot? {
        try await tree().workspaces.flatMap(\.screens).flatMap(\.panes).first { $0.tabs.contains { $0.surface == surface } }
    }

    /// Types `command` into `surface` and returns output up to `sentinel`.
    func run(_ command: String, in surface: SurfaceID, until sentinel: String) async throws -> String {
        let attachment = try await TerminalAttachment.attach(
            endpoint: endpoint,
            target: .init(surface: surface, generation: identity.generation),
            size: CellSize(cols: 200, rows: 50), claimGeometry: true)
        let watchdog = Task {
            try await Task.sleep(for: .seconds(20))
            await attachment.detach()
        }
        await attachment.write(Data((command + "\r").utf8))
        var output = ""
        for await event in attachment.events {
            guard case .output(let data, _) = event else { continue }
            output += String(decoding: data, as: UTF8.self)
            if output.contains(sentinel) { break }
        }
        watchdog.cancel()
        await attachment.detach()
        return output
    }
}
