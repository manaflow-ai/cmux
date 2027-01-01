import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
@testable import CmuxNextSettings
import CmuxNextSidebar
import CmuxNextTabs
import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import Testing

/// `newTerminal.opensWorkspace` ("New Terminal Opens a Workspace (cmux classic)") applies to
/// explicit New Terminal controls (such as the sidebar New Terminal item), with Option reversing
/// it for one click. New Tab actions (`Cmd-T`/`newTab.default`, `newTab.ofKind`, the strip `+`,
/// `File > New Tab`, positioned new-tab actions, `newTab.horizontal`), keyboard shortcuts for
/// `newSurface` (`.registry` and `.ghostty` routes), and `remote.openTerminalHere` must open a
/// terminal tab in the current workspace/pane rather than redirecting to a new workspace
/// (https://github.com/manaflow-ai/cmux/issues/34431, Work style: Terminals #86080).
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(2)))
struct OpensWorkspaceNewTabTests {
    /// Stand-in daemon behind a bridge: advertises one workspace (`k1`) with one screen, one pane
    /// (`10`), and one terminal tab (`100`), and logs every command it receives so each test asserts
    /// whether the app sent `new-tab` or `create-workspace`.
    private static let daemonScript = #"""
    import json, sys
    log = open(sys.argv[1], 'a')
    next_surface = 101
    next_ws = 2
    print('{"ok":true}', file=sys.stderr, flush=True)
    for line in sys.stdin:
        request = json.loads(line)
        cmd, data = request.get('cmd'), {}
        log.write(f"{cmd}\n")
        log.flush()
        if cmd == 'identify':
            data = {
                'app': 'cmux-tui', 'protocol': 12, 'session': 's-local', 'registry_id': 's-local',
                'generation': 'opens-ws-test', 'capabilities': [],
            }
        elif cmd == 'list-workspaces':
            data = {
                'registry_id': 's-local',
                'workspaces': [{
                    'id': 1, 'key': 'k1', 'name': 'First',
                    'screens': [{
                        'id': 2, 'active': True, 'active_pane': 10,
                        'layout': {'type': 'leaf', 'pane': 10},
                        'panes': [{
                            'id': 10,
                            'tabs': [{'surface': 100, 'title': 'zsh', 'kind': 'pty', 'cwd': '/tmp'}],
                        }],
                    }],
                }],
            }
        elif cmd == 'new-tab':
            data = {'surface': next_surface}
            next_surface += 1
        elif cmd == 'create-workspace':
            data = {'id': next_ws, 'key': request.get('key') or f'k{next_ws}'}
            next_ws += 1
        elif cmd == 'create-terminal':
            data = {
                'surface': next_surface, 'terminal_id': request.get('terminal_id') or f't-{next_surface}',
                'pane': 20, 'screen': 20, 'workspace': next_ws,
                'key': request.get('key') or f'k{next_ws}', 'lifecycle': 'running', 'replayed': False,
            }
            next_surface += 1
            next_ws += 1
        print(json.dumps({'id': request.get('id'), 'ok': True, 'data': data}), flush=True)
    """#

    private static let creationCommands: Set<String> = ["new-tab", "create-workspace", "create-terminal"]
    private static let sidebarNewTerminalRef = LayoutItemRef(kind: LayoutItemRef.builtInKind,
                                                             value: SidebarBuiltIn.newTerminal.rawValue)

    private static func commands(_ log: URL) -> [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private static func creationCommands(in log: URL, after index: Int) -> [String] {
        let all = commands(log)
        guard index < all.count else { return [] }
        return all[index...].filter { creationCommands.contains($0) }
    }

    private static func waitForCreation(in log: URL, after index: Int) async -> [String] {
        for _ in 0..<500 {
            let created = creationCommands(in: log, after: index)
            if !created.isEmpty { return created }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return creationCommands(in: log, after: index)
    }

    /// Runs `body` with the real app action bindings, settings loaded from `cmux.json`, one window
    /// showing workspace `k1` with its terminal pane focused, and the stand-in daemon command log.
    private static func withApp(opensWorkspace: Bool, terminalTemplate: Bool,
                                _ body: (AppServices, WindowController, PaneController, URL) async throws -> Void) async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)

        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-opens-ws-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configURL = directory.appending(path: "cmux.json")
        var config: [String: Any] = ["newTerminal": ["opensWorkspace": opensWorkspace]]
        if terminalTemplate { config["tabs"] = ["newTabTemplate": "terminal"] }
        let data = try JSONSerialization.data(withJSONObject: config)
        try data.write(to: configURL)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: services.registry, design: DesignSettings(),
                                          fileURL: configURL, managedReader: FixedManagedPreferenceReader(ManagedPreferences()),
                                          managedWatchFiles: [])
        await settings.reload()
        services.settings = settings
        try #require(settings.snapshot.newTerminalOpensWorkspace == opensWorkspace)
        try #require(settings.snapshot.newTabTemplate == (terminalTemplate ? .terminal : nil))

        let log = directory.appending(path: "daemon.log")
        let bridge = DaemonBridge.fakePython(["-c", Self.daemonScript, log.path])
        let connection = DaemonConnection(endpoint: .init(socketPath: "/tmp/cmux-opens-ws-\(UUID().uuidString).sock", bridge: bridge),
                                          configuration: .init(requiredCapabilities: [], terminalEnvironment: nil))
        let identity = try await connection.start()
        services.daemon.start(first: { .success((connection, identity)) }, makeConnection: { connection })
        defer { services.daemon.shutdownConnection() }
        try await PlacementStaleRowsGalleryTests.waitForInitialSnapshot(services)

        services.windows.ordersWindowsIn = false
        let controller = try #require(services.windows.openWindow(workspaces: ["k1"],
                                                                  frame: CGRect(x: 100, y: 100, width: 1000, height: 700)))
        defer {
            controller.teardown()
            controller.window?.close()
        }
        for _ in 0..<200 where controller.workspaceContent?.panes.count != 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let pane = try #require(controller.workspaceContent?.panes.values.first, "window did not mount workspace pane")
        controller.focus.send(.focusPane(pane.paneKey, source: .programmatic))
        for _ in 0..<200 where controller.focusedPane !== pane {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(services.windows.active === controller)
        try #require(controller.focusedPane === pane)
        try await body(services, controller, pane, log)
    }

    /// Runs `trigger`, awaits any tracked work, and returns the daemon creation commands sent.
    private static func recordCreation(services: AppServices, log: URL, _ trigger: () -> Void) async -> [String] {
        let before = commands(log).count
        let work = services.registry.capturingWork(trigger)
        for task in work { _ = await task.value }
        return await waitForCreation(in: log, after: before)
    }

    // MARK: - 1. New Tab family (Work style: Terminals + newTerminal.opensWorkspace = true)

    @Test(arguments: [
        "newTab.default",
        "newTab.ofKind",
        "newTab.toRight",
        "newTab.afterCurrent",
        "newTab.atStart",
        "newTab.atEnd",
        "newTab.horizontal",
    ] as [ActionID])
    func newTabActionsOpenATerminalTabInCurrentWorkspaceUnderTerminalsWorkStyle(actionID: ActionID) async throws {
        try await Self.withApp(opensWorkspace: true, terminalTemplate: true) { services, _, _, log in
            let created = await Self.recordCreation(services: services, log: log) {
                #expect(services.registry.perform(actionID, invocation: ActionInvocation(origin: .user)))
            }
            #expect(created == ["new-tab"],
                    "\(actionID.rawValue) redirected to a new workspace instead of opening a tab: \(created)")
        }
    }

    @Test func cmdTFileMenuAndTabStripPlusOpenATerminalTabInCurrentWorkspace() async throws {
        try await Self.withApp(opensWorkspace: true, terminalTemplate: true) { services, _, pane, log in
            // Cmd-T via RegistryKeyBindings
            let cmdT = await Self.recordCreation(services: services, log: log) {
                #expect(RegistryKeyBindings(services.registry).run(
                    KeyBinding(keys: [], command: "newTab.default"), keyContext: services.registry.context
                ))
            }
            #expect(cmdT == ["new-tab"], "Cmd-T redirected to a new workspace: \(cmdT)")

            // File > New Tab menu item
            let menuItem = try #require(services.registry.makeMenuItem(for: "newTab.default"))
            let menuAction = try #require(menuItem.action)
            let fromMenu = await Self.recordCreation(services: services, log: log) {
                #expect(NSApplication.shared.sendAction(menuAction, to: menuItem.target, from: menuItem))
            }
            #expect(fromMenu == ["new-tab"], "File > New Tab redirected to a new workspace: \(fromMenu)")

            // Tab strip `+`
            let stripPlus = await Self.recordCreation(services: services, log: log) {
                pane.handle(.newTab(after: nil, opensWorkspace: false, sameKind: false))
            }
            #expect(stripPlus == ["new-tab"], "Tab strip '+' redirected to a new workspace: \(stripPlus)")

            // Tab strip Option+`+` (`newTab.ofKind`)
            let stripOptionPlus = await Self.recordCreation(services: services, log: log) {
                pane.handle(.newTab(after: nil, opensWorkspace: false, sameKind: true))
            }
            #expect(stripOptionPlus == ["new-tab"], "Tab strip Option+'+' redirected to a new workspace: \(stripOptionPlus)")

            // Tab group editor New Tab (`StripNewTab.requestInGroup`)
            let inGroup = await Self.recordCreation(services: services, log: log) {
                StripNewTab.requestInGroup(selected: pane.selectedTab?.id, groupTabs: [pane.selectedTab?.id].compactMap { $0 },
                                           pane: pane.paneKey, machineID: pane.daemon.machineID) { id, invocation in
                    #expect(services.registry.perform(id, invocation: invocation))
                }
            }
            #expect(inGroup == ["new-tab"], "Tab group New Tab redirected to a new workspace: \(inGroup)")
        }
    }

    @Test func newTabOfKindOnATerminalTabStaysInCurrentWorkspaceEvenInGUIWorkStyle() async throws {
        try await Self.withApp(opensWorkspace: true, terminalTemplate: false) { services, _, _, log in
            let created = await Self.recordCreation(services: services, log: log) {
                #expect(services.registry.perform("newTab.ofKind", invocation: ActionInvocation(origin: .user)))
            }
            #expect(created == ["new-tab"], "newTab.ofKind redirected to a new workspace in GUI work style: \(created)")
        }
    }

    // MARK: - 2. Keyboard shortcuts for `newSurface` (`.registry` and `.ghostty` routes)

    @Test func newSurfaceShortcutsOpenATerminalTabInCurrentWorkspace() async throws {
        try await Self.withApp(opensWorkspace: true, terminalTemplate: false) { services, controller, _, log in
            let context = KeyContext(bits: services.registry.context)

            // `.registry` route via KeyRouter (Ctrl-` default shortcut)
            let registryRoute = await Self.recordCreation(services: services, log: log) {
                services.keyRouter.run(
                    KeyRouter.Candidate(id: "newSurface", tier: .navigation, source: .registry(argument: nil)),
                    context: context, window: controller.state.id
                )
            }
            #expect(registryRoute == ["new-tab"],
                    "KeyRouter .registry newSurface shortcut redirected to a new workspace: \(registryRoute)")

            // Direct RegistryKeyBindings.run (chords / held-key replay)
            let directBinding = await Self.recordCreation(services: services, log: log) {
                #expect(RegistryKeyBindings(services.registry).run(
                    KeyBinding(keys: [], command: "newSurface"), keyContext: services.registry.context
                ))
            }
            #expect(directBinding == ["new-tab"],
                    "RegistryKeyBindings.run newSurface redirected to a new workspace: \(directBinding)")

            // `.ghostty` route via KeyRouter
            let ghosttyRoute = await Self.recordCreation(services: services, log: log) {
                services.keyRouter.run(
                    KeyRouter.Candidate(id: "newSurface", tier: .navigation, source: .ghostty(arguments: [:])),
                    context: context, window: controller.state.id
                )
            }
            #expect(ghosttyRoute == ["new-tab"],
                    "KeyRouter .ghostty newSurface shortcut redirected to a new workspace: \(ghosttyRoute)")

            // Ghostty terminal host action (`new_tab` -> `newSurface`)
            let ghosttyHostAction = await Self.recordCreation(services: services, log: log) {
                #expect(services.terminalDelegate.performAppAction(.newTab))
            }
            #expect(ghosttyHostAction == ["new-tab"],
                    "Ghostty new_tab host action redirected to a new workspace: \(ghosttyHostAction)")
        }
    }

    // MARK: - 3. `remote.openTerminalHere`

    @Test func remoteOpenTerminalHereOpensATerminalTabInTargetPane() async throws {
        try await Self.withApp(opensWorkspace: true, terminalTemplate: false) { services, _, pane, log in
            let invocation = ActionInvocation(
                target: ActionTargetRef(kind: .pane, id: pane.paneKey),
                arguments: ["machine": .string(MachineRegistry.localID)],
                origin: .user
            )
            let created = await Self.recordCreation(services: services, log: log) {
                #expect(services.registry.perform("remote.openTerminalHere", invocation: invocation))
            }
            #expect(created == ["new-tab"],
                    "remote.openTerminalHere redirected to a new workspace instead of opening in pane: \(created)")
        }
    }

    // MARK: - 4. Explicit New Terminal controls + Option toggle inversion preserve expected behavior

    @Test func explicitNewTerminalControlsFollowSettingAndOptionToggleWhenSettingIsOn() async throws {
        try await Self.withApp(opensWorkspace: true, terminalTemplate: false) { services, controller, _, log in
            // Plain click on sidebar New Terminal control -> opens a new workspace.
            let sidebarClick = await Self.recordCreation(services: services, log: log) {
                controller.sidebar.activate(Self.sidebarNewTerminalRef, opensWorkspace: false)
            }
            #expect(sidebarClick.contains("create-workspace") && !sidebarClick.contains("new-tab"),
                    "Sidebar New Terminal click did not open a workspace with setting on: \(sidebarClick)")

            // Option-click on sidebar New Terminal control -> one-shot override opens a tab here.
            let sidebarOptionClick = await Self.recordCreation(services: services, log: log) {
                controller.sidebar.activate(Self.sidebarNewTerminalRef, opensWorkspace: true)
            }
            #expect(sidebarOptionClick == ["new-tab"],
                    "Option-click on sidebar New Terminal did not invert to a tab: \(sidebarOptionClick)")

            // Direct non-shortcut user invocation (palette / menu) -> opens a new workspace.
            let directUser = await Self.recordCreation(services: services, log: log) {
                #expect(services.registry.perform("newSurface", invocation: ActionInvocation(origin: .user)))
            }
            #expect(directUser.contains("create-workspace") && !directUser.contains("new-tab"),
                    "Direct user newSurface did not open a workspace with setting on: \(directUser)")

            // CLI origin never redirects to a new workspace.
            let fromCLI = await Self.recordCreation(services: services, log: log) {
                #expect(services.registry.perform("newSurface", invocation: ActionInvocation(origin: .cli)))
            }
            #expect(fromCLI == ["new-tab"], "CLI newSurface must stay a tab: \(fromCLI)")
        }
    }

    @Test func explicitNewTerminalControlsFollowSettingAndOptionToggleWhenSettingIsOff() async throws {
        try await Self.withApp(opensWorkspace: false, terminalTemplate: false) { services, controller, _, log in
            // Plain click on sidebar New Terminal control with setting off -> opens a tab here.
            let sidebarClick = await Self.recordCreation(services: services, log: log) {
                controller.sidebar.activate(Self.sidebarNewTerminalRef, opensWorkspace: false)
            }
            #expect(sidebarClick == ["new-tab"],
                    "Sidebar New Terminal click opened a workspace with setting off: \(sidebarClick)")

            // Option-click on sidebar New Terminal control with setting off -> one-shot override opens a workspace.
            let sidebarOptionClick = await Self.recordCreation(services: services, log: log) {
                controller.sidebar.activate(Self.sidebarNewTerminalRef, opensWorkspace: true)
            }
            #expect(sidebarOptionClick.contains("create-workspace") && !sidebarOptionClick.contains("new-tab"),
                    "Option-click on sidebar New Terminal did not invert to a workspace with setting off: \(sidebarOptionClick)")
        }
    }
}
