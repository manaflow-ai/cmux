import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextAppCore
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextLayout
@testable import CmuxNextSettings
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Foundation
import Testing

/// Follow-up to #86080 (`Settings > General > Work style: Terminals`, `tabs.newTabTemplate = "terminal"`):
/// every GUI workspace creation entrypoint, empty-workspace Cmd-T, empty-workspace repair, and
/// `NewWorkspaceDecision` must open a terminal rather than the New Tab page, while keeping
/// close-selection, folded-group unfolding, and safe key-hold behavior.
@MainActor @Suite(.closesItsWindows, .serialized)
struct WorkStyleTerminalsEntrypointsTests {
    private nonisolated struct ReadReport: DaemonRequest {
        typealias Response = Report
        static let command = "test-report"
    }

    private nonisolated struct ResetReport: DaemonRequest {
        typealias Response = EmptyResponse
        static let command = "test-reset"
    }

    private nonisolated struct Report: Decodable, Sendable {
        struct Entry: Decodable, Sendable {
            let cmd: String
            let key: String?
        }
        let entries: [Entry]
    }

    /// Scripted in-process daemon that records every `create-terminal` and `new-conversation-tab`
    /// command the app sends, while answering workspace/profile/personal requests cleanly.
    private static let daemonScript = #"""
    import json, sys
    entries = []
    next_ws = 10
    next_surface = 100
    next_pane = 200
    rev = 1
    profiles = [
        {'id': 'default', 'name': 'Default', 'index': 0},
        {'id': 'room-empty', 'name': 'Empty', 'index': 1},
        {'id': 'room-empty-2', 'name': 'Empty 2', 'index': 2},
    ]
    workspaces = [
        {
            'id': 1, 'key': 'k1', 'name': 'Workspace 1',
            'screens': [{'id': 1, 'layout': {'type': 'leaf', 'pane': 1}, 'panes': [{'id': 1, 'tabs': []}]}],
        },
        {'id': 2, 'key': 'k-empty', 'name': 'Empty Workspace', 'screens': []},
        {'id': 3, 'key': 'k-empty-2', 'name': 'Empty Workspace 2', 'screens': []},
    ]
    groups = [{'id': 'grp-1', 'name': 'Work', 'index': 0, 'collapsed': False}]
    pins = [
        {'session_id': 's-local', 'workspace_key': 'k1', 'profile': 'default'},
        {'session_id': 's-local', 'workspace_key': 'k-empty', 'profile': 'default'},
        {'session_id': 's-local', 'workspace_key': 'k-empty-2', 'profile': 'default'},
    ]
    personal_workspaces = [
        {'session_id': 's-local', 'workspace_key': 'k1', 'index': 0, 'group': 'grp-1'},
        {'session_id': 's-local', 'workspace_key': 'k-empty', 'index': 1},
        {'session_id': 's-local', 'workspace_key': 'k-empty-2', 'index': 2},
    ]
    def answer(req_id, data):
        print(json.dumps({'id': req_id, 'ok': True, 'data': data}), flush=True)
    print('{"ok":true}', file=sys.stderr, flush=True)
    for line in sys.stdin:
        req = json.loads(line)
        cmd = req.get('cmd')
        req_id = req.get('id')
        if cmd == 'identify':
            answer(req_id, {
                'app': 'cmux-tui', 'protocol': 12, 'session': 's-local', 'registry_id': 's-local',
                'generation': 'g1',
                'capabilities': [
                    'profiles-v1', 'personal-mixed-order-v1', 'agent-session-tabs-v1',
                    'conversation-tabs-v1', 'workspace-kind-v1', 'create-terminal-workspace-v1',
                ],
            })
        elif cmd == 'list-workspaces':
            answer(req_id, {'registry_id': 's-local', 'workspaces': workspaces})
        elif cmd == 'list-personal':
            answer(req_id, {
                'personal_revision': rev,
                'sessions': [{'session_id': 's-local'}],
                'profiles': profiles,
                'groups': groups,
                'pins': pins,
                'workspaces': personal_workspaces,
            })
        elif cmd == 'event-sequence':
            answer(req_id, {'sequence': 0})
        elif cmd == 'create-workspace':
            next_ws += 1
            rev += 1
            key = req.get('key') or f'ws-{next_ws}'
            workspaces.append({'id': next_ws, 'key': key, 'name': req.get('name') or key, 'screens': []})
            answer(req_id, {'workspace': next_ws, 'key': key, 'workspace_revision': rev, 'replayed': False})
        elif cmd == 'create-terminal':
            next_surface += 1
            next_pane += 1
            rev += 1
            key = req.get('key')
            ws_id = req.get('workspace')
            if not key and ws_id is not None:
                for ws in workspaces:
                    if ws['id'] == ws_id:
                        key = ws['key']
                        break
            if not key:
                next_ws += 1
                key = f'ws-{next_ws}'
            if ws_id is None:
                next_ws += 1
                ws_id = next_ws
                workspaces.append({
                    'id': ws_id, 'key': key, 'name': req.get('workspace_name') or key,
                    'screens': [{'id': 1, 'layout': {'type': 'leaf', 'pane': next_pane}, 'panes': [{'id': next_pane, 'tabs': []}]}],
                })
            else:
                for ws in workspaces:
                    if ws['id'] == ws_id and not ws.get('screens'):
                        ws['screens'] = [{'id': 1, 'layout': {'type': 'leaf', 'pane': next_pane}, 'panes': [{'id': next_pane, 'tabs': []}]}]
            entries.append({'cmd': 'create-terminal', 'key': key})
            answer(req_id, {
                'surface': next_surface,
                'terminal_id': req.get('terminal_id') or f'term-{next_surface}',
                'pane': next_pane,
                'screen': 1,
                'workspace': ws_id,
                'key': key,
                'lifecycle': 'running',
                'replayed': False,
            })
        elif cmd == 'new-conversation-tab':
            next_surface += 1
            rev += 1
            ws_id = req.get('workspace')
            key = None
            for ws in workspaces:
                if ws['id'] == ws_id:
                    key = ws['key']
                    break
            entries.append({'cmd': 'new-conversation-tab', 'key': key})
            answer(req_id, {
                'surface': next_surface,
                'tab_resource_id': f'tab_{next_surface}',
                'replayed': False,
            })
        elif cmd == 'create-profile':
            rev += 1
            prof = {'id': req['id'], 'name': req.get('name') or 'Space', 'index': len(profiles)}
            profiles.append(prof)
            print(json.dumps({'event': 'personal-changed'}), flush=True)
            answer(req_id, {'profile': prof, 'changed': True})
        elif cmd == 'test-reset':
            entries.clear()
            answer(req_id, {})
        elif cmd == 'test-report':
            answer(req_id, {'entries': entries})
        else:
            answer(req_id, {'changed': True})
    """#

    @MainActor
    private final class Fixture {
        let services: AppServices
        let connection: DaemonConnection
        let controller: WindowController?
        let tempDir: URL

        init(template: String, openInitialWindow: Bool = true) async throws {
            _ = NSApplication.shared
            tempDir = FileManager.default.temporaryDirectory.appending(path: "cmux-workstyle-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let configURL = tempDir.appending(path: "cmux.json")
            try Data(#"{"tabs":{"newTabTemplate":"\#(template)"}}"#.utf8).write(to: configURL)

            services = AppServices(
                environment: AppEnvironment.current([:]),
                agentPaneEnvironment: ["CMUX_NEXT_AGENT_PANE_DEV_URL": "http://127.0.0.1:9"]
            )
            AppActions.bind(services)
            let settings = SettingsController(
                writer: TestSettingsWriter(),
                registry: services.registry,
                design: DesignSettings(),
                fileURL: configURL,
                managedReader: FixedManagedPreferenceReader(ManagedPreferences()),
                managedWatchFiles: []
            )
            await settings.reload()
            services.settings = settings
            try #require(services.settings?.snapshot.newTabTemplate?.rawValue == template)

            services.agentTabs.localHost = AgentSessionRef.host(installID: "test-workstyle")
            try #require(services.agentTabs.canHostChat, "test environment must enable New Tab page hosting")

            let bridge = DaemonBridge.fakePython(["-c", WorkStyleTerminalsEntrypointsTests.daemonScript])
            let conn = DaemonConnection(
                endpoint: .init(socketPath: "/tmp/cmux-ws-\(UUID().uuidString).sock", bridge: bridge),
                configuration: .init(requiredCapabilities: [], terminalEnvironment: nil)
            )
            connection = conn
            let identity = try await conn.start()
            services.daemon.start(first: { .success((conn, identity)) }, makeConnection: { conn })

            let deadline = ContinuousClock.now + .seconds(10)
            while !(services.daemon.connection != nil && services.daemon.store.isLoaded && services.machines.local.store.personal.isLoaded),
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(services.daemon.store.isLoaded && services.machines.local.store.personal.isLoaded)
            try #require(services.agentTabs.opensFirstPage(on: services.daemon))

            services.windows.ordersWindowsIn = false
            let previousKeepsEmpty = services.emptyWorkspaces.keepsEmpty
            services.emptyWorkspaces.keepsEmpty = {
                $0.rawValue == "k-empty" || $0.rawValue == "k-empty-2" || previousKeepsEmpty($0)
            }
            if openInitialWindow {
                let opened = try #require(services.windows.openWindow(
                    workspaces: ["k1", "k-empty"],
                    frame: CGRect(x: 100, y: 100, width: 900, height: 600)
                ))
                services.windows.select("k1", in: opened.state)
                controller = opened
            } else {
                controller = nil
            }
        }

        func reset() async throws {
            _ = try await connection.request(ResetReport())
        }

        func waitForFirstTab(count expected: Int = 1) async throws -> [Report.Entry] {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                let report = try await connection.request(ReadReport())
                if report.entries.count >= expected { return report.entries }
                try await Task.sleep(for: .milliseconds(20))
            }
            return try await connection.request(ReadReport()).entries
        }

        func stop() {
            services.daemon.shutdownConnection()
            for c in services.windows.controllers {
                c.teardown()
                c.window?.close()
            }
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    @Test func windowManagerCreationEntrypointsOpenTerminalUnderTerminalsWorkStyle() async throws {
        let fixture = try await Fixture(template: "terminal")
        defer { fixture.stop() }
        let services = fixture.services
        let controller = try #require(fixture.controller)

        // 1. WindowManager.newWorkspace(in:on:at:) — sidebar double-click / group + / empty fallback.
        try await fixture.reset()
        services.windows.newWorkspace(in: controller.state)
        let afterNewWorkspace = try await fixture.waitForFirstTab()
        #expect(afterNewWorkspace.map(\.cmd) == ["create-terminal"],
                "newWorkspace(in:) should open a terminal, got \(afterNewWorkspace.map(\.cmd))")

        // 2. WindowManager.newWindow(holdingKeysFrom:) — Cmd-Shift-N: opens terminal and must not leave a New Tab page key hold.
        try await fixture.reset()
        _ = services.windows.newWindow(holdingKeysFrom: controller.window)
        #expect(!services.keyRouter.newTabInputCoordinator.followsNewWindow,
                "newWindow under Terminals work style must not start a New Tab page key hold")
        let afterNewWindow = try await fixture.waitForFirstTab()
        #expect(afterNewWindow.map(\.cmd) == ["create-terminal"],
                "newWindow should open a terminal, got \(afterNewWindow.map(\.cmd))")

        // 3. WindowManager.createWorkspace(newTabPage: true) — shared helper used by FirstWorkspaceLaunch and WindowManager.restore.
        try await fixture.reset()
        _ = await services.windows.createWorkspace(newTabPage: true)
        let afterCreate = try await fixture.waitForFirstTab()
        #expect(afterCreate.map(\.cmd) == ["create-terminal"],
                "createWorkspace(newTabPage: true) should open a terminal under Terminals work style, got \(afterCreate.map(\.cmd))")

        // 4. WindowManager.reopenOrCreateWindow() when no open or closed window exists.
        let fresh = try await Fixture(template: "terminal", openInitialWindow: false)
        defer { fresh.stop() }
        try await fresh.reset()
        fresh.services.windows.reopenOrCreateWindow()
        let afterReopen = try await fresh.waitForFirstTab()
        #expect(afterReopen.map(\.cmd) == ["create-terminal"],
                "reopenOrCreateWindow should open a terminal under Terminals work style, got \(afterReopen.map(\.cmd))")
    }

    @Test func workspaceGroupNewWorkspaceOpensTerminalUnderTerminalsWorkStyle() async throws {
        let fixture = try await Fixture(template: "terminal")
        defer { fixture.stop() }
        try await fixture.reset()

        let ran = fixture.services.registry.perform(
            "workspaceGroup.newWorkspace",
            invocation: ActionInvocation(target: ActionTargetRef(kind: .workspaceGroup, id: "grp-1"), origin: .user)
        )
        #expect(ran)
        let entries = try await fixture.waitForFirstTab()
        #expect(entries.map(\.cmd) == ["create-terminal"],
                "workspaceGroup.newWorkspace should open a terminal, got \(entries.map(\.cmd))")
    }

    @Test func workspaceVerbEntrypointsOpenTerminalUnderTerminalsWorkStyle() async throws {
        let fixture = try await Fixture(template: "terminal")
        defer { fixture.stop() }
        let services = fixture.services
        let target = ActionTargetRef(kind: .workspace, id: "k1")

        let verbs: [(ActionID, ActionInvocation)] = [
            ("workspace.newAbove", ActionInvocation(target: target, origin: .user)),
            ("workspace.newBelow", ActionInvocation(target: target, origin: .user)),
            ("workspace.newAtTop", ActionInvocation(target: target, origin: .user)),
            ("workspace.newAtBottom", ActionInvocation(target: target, origin: .user)),
            ("workspace.newInNewGroup", ActionInvocation(target: target, origin: .user)),
            ("workspace.newOnMachine", ActionInvocation(arguments: ["machine": .string(MachineRegistry.localID)], origin: .user)),
            ("workspace.newLikeThis", ActionInvocation(target: ActionTargetRef(kind: .workspace, id: "k-empty"), origin: .user)),
        ]

        for (action, invocation) in verbs {
            try await fixture.reset()
            let ran = services.registry.perform(action, invocation: invocation)
            #expect(ran, "\(action.rawValue) did not run")
            let entries = try await fixture.waitForFirstTab()
            #expect(entries.map(\.cmd) == ["create-terminal"],
                    "\(action.rawValue) should open a terminal under Terminals work style, got \(entries.map(\.cmd))")
        }
    }

    @Test func spaceEntrypointsAndEmptySpaceSwitchOpenTerminalUnderTerminalsWorkStyle() async throws {
        let fixture = try await Fixture(template: "terminal")
        defer { fixture.stop() }
        let services = fixture.services
        let controller = try #require(fixture.controller)
        let emptyRoom = ProfileID(rawValue: "room-empty")

        // 1. Switching into an empty space creates its first workspace as a terminal.
        try await fixture.reset()
        services.windows.switchProfile(emptyRoom, in: controller.state)
        let afterSwitch = try await fixture.waitForFirstTab()
        #expect(afterSwitch.map(\.cmd) == ["create-terminal"],
                "switchProfile into empty space should open a terminal, got \(afterSwitch.map(\.cmd))")

        // 2. space.newWorkspace
        try await fixture.reset()
        #expect(services.registry.perform(
            "space.newWorkspace",
            invocation: ActionInvocation(target: ActionTargetRef(kind: .profile, id: "default"), origin: .user)
        ))
        let afterSpaceNewWorkspace = try await fixture.waitForFirstTab()
        #expect(afterSpaceNewWorkspace.map(\.cmd) == ["create-terminal"],
                "space.newWorkspace should open a terminal, got \(afterSpaceNewWorkspace.map(\.cmd))")

        // 3. space.newWindow
        try await fixture.reset()
        #expect(services.registry.perform(
            "space.newWindow",
            invocation: ActionInvocation(target: ActionTargetRef(kind: .profile, id: "default"), origin: .user)
        ))
        let afterSpaceNewWindow = try await fixture.waitForFirstTab()
        #expect(afterSpaceNewWindow.map(\.cmd) == ["create-terminal"],
                "space.newWindow should open a terminal, got \(afterSpaceNewWindow.map(\.cmd))")

        // 4. space.openInNewWindow on a space with no workspaces yet
        try await fixture.reset()
        #expect(services.registry.perform(
            "space.openInNewWindow",
            invocation: ActionInvocation(target: ActionTargetRef(kind: .profile, id: "room-empty-2"), origin: .user)
        ))
        let afterOpenInNewWindow = try await fixture.waitForFirstTab()
        #expect(afterOpenInNewWindow.map(\.cmd) == ["create-terminal"],
                "space.openInNewWindow on empty space should open a terminal, got \(afterOpenInNewWindow.map(\.cmd))")
    }

    @Test func emptyWorkspaceCmdTAndRepairOpenTerminalUnderTerminalsWorkStyle() async throws {
        let fixture = try await Fixture(template: "terminal")
        defer { fixture.stop() }
        let services = fixture.services
        let controller = try #require(fixture.controller)

        // 1. Empty workspace Cmd-T (`TabLifecycle.newTabOfPaneKind` empty fallback).
        services.windows.select("k-empty", in: controller.state)
        controller.showWorkspace(requested: "k-empty")
        try #require(controller.focusedPane == nil)
        try await fixture.reset()
        #expect(services.registry.perform("newTab.default", invocation: ActionInvocation(origin: .user)))
        let afterCmdT = try await fixture.waitForFirstTab()
        #expect(afterCmdT.map(\.cmd) == ["create-terminal"],
                "Cmd-T in an empty workspace should open a terminal under Terminals work style, got \(afterCmdT.map(\.cmd))")

        // 2. EmptyWorkspaceRepair.createFirst installed by WorkspaceContentController.
        let secondEmptyKey = WorkspaceKey(rawValue: "k-empty-2")
        try await fixture.reset()
        let createFirst = try #require(services.emptyWorkspaces.createFirst)
        _ = try await createFirst(secondEmptyKey)
        let afterRepair = try await fixture.waitForFirstTab()
        #expect(afterRepair.map(\.cmd) == ["create-terminal"],
                "EmptyWorkspaceRepair.createFirst should open a terminal under Terminals work style, got \(afterRepair.map(\.cmd))")
    }

    @Test func newWorkspaceDecisionRespectsTerminalFirstFact() {
        var tabFacts = NewWorkspaceDecision.TabFacts()
        tabFacts.canHostChat = true
        tabFacts.hasLocalHost = true
        tabFacts.holdsTabs = true
        tabFacts.daemonIsLocal = true
        let facts = NewWorkspaceDecision.Facts(
            origin: ActionOrigin.user.rawValue,
            runOrigin: nil,
            focus: nil,
            activate: nil,
            hasMachine: false,
            machineConnected: false,
            inheritsWindowCwd: true,
            focusedOnHome: true,
            hasOpenWindow: true,
            sourceWindow: "w1",
            targetWindow: "w1",
            tabs: tabFacts,
            terminalFirst: true
        )
        let decision = NewWorkspaceDecision(WorkspaceSpawn(newTabPage: true), facts: facts)
        #expect(decision.byPerson)
        #expect(!decision.opensNewTabPage, "terminalFirst must suppress opensNewTabPage even before FFI re-pin")
        #expect(!decision.opensPage)
        #expect(!decision.holdsPageKeys)
        #expect(decision.holdsTerminalKeys)
    }

    @Test func newWorkspaceDecisionFallbackAndSpawnWorkStyleHelper() {
        let fallbackFacts = NewWorkspaceDecision.Facts(
            origin: ActionOrigin.user.rawValue,
            runOrigin: nil,
            focus: nil,
            activate: nil,
            hasMachine: false,
            machineConnected: false,
            inheritsWindowCwd: true,
            focusedOnHome: true,
            hasOpenWindow: true,
            sourceWindow: "w1",
            targetWindow: "w1",
            tabs: NewWorkspaceDecision.TabFacts(),
            terminalFirst: true
        )
        let fallback = NewWorkspaceDecision(fallback: WorkspaceSpawn(newTabPage: true), facts: fallbackFacts)
        #expect(fallback.byPerson)
        #expect(!fallback.opensNewTabPage, "FFI fallback must suppress opensNewTabPage when terminalFirst is true")

        var terminalSpawn = WorkspaceSpawn()
        terminalSpawn.applyWorkStyle(wantsNewTabPage: true, byPerson: true, terminals: true)
        #expect(!terminalSpawn.opensNewTabPage)
        #expect(terminalSpawn.personsTerminalWorkspace)
        #expect(terminalSpawn.closeRelation(setting: NewWorkspaceDefaultSlot(placement: .afterCurrent)) == .task)

        var guiSpawn = WorkspaceSpawn()
        guiSpawn.applyWorkStyle(wantsNewTabPage: true, byPerson: true, terminals: false)
        #expect(guiSpawn.opensNewTabPage)
        #expect(!guiSpawn.personsTerminalWorkspace)

        var cliSpawn = WorkspaceSpawn()
        cliSpawn.applyWorkStyle(wantsNewTabPage: false, byPerson: false, terminals: true)
        #expect(!cliSpawn.opensNewTabPage)
        #expect(!cliSpawn.personsTerminalWorkspace)
        #expect(cliSpawn.closeRelation(setting: NewWorkspaceDefaultSlot(placement: .afterCurrent)) == .none)
    }
}
