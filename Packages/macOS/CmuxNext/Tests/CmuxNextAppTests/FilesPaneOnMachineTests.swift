import AppKit
import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextDaemonService
import CmuxNextLayout
import CmuxNextPages
import CmuxNextRemote
import Foundation
import Testing
@testable import CmuxNextApp
@testable import CmuxNextDaemon

/// Open Files and Open Files as Pane from a pane of another machine (an SSH or Cloud workspace):
/// the tree is that machine's, on the pane's folder there, never the same path on this Mac.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct FilesPaneOnMachineTests {
    nonisolated private static let actions = ["palette.openFilesPane", "files.open"]

    nonisolated private static let machineSession = "move-vm"

    enum Refused: CaseIterable { case offline, servesNoFiles, namesNoFolder }
    enum Elsewhere: CaseIterable { case terminal, terminalWithNoFolder, terminalThatIsGone, terminalOfLostMachine, terminalOfUnknownMachine, chat, chatOfUnknownMachine, tree, treeOfUnknownMachine }
    enum Folder: CaseIterable { case plain, withLineBreak, tooLong }
    enum Kept: CaseIterable { case byItsMachine, byThisMac, byThisMacOfAGoneMachine, byThisMacBeforeItsMachine, byAnotherMachine, folderOfThisMac }

    /// The tree of a pane in a chat's dock (`docked`) opens beside the dock, never as a tab on top of the chat.
    @Test(arguments: actions, [false, true])
    func aMachinesPaneOpensItsOwnFolder(_ action: String, _ docked: Bool) throws {
        let fixture = try Self.fixture(docked: docked)
        defer { fixture.close() }
        let services = fixture.services, trees = services.viewers.fileTrees, content = try #require(fixture.controller.content)
        content.applyCurrent()
        try #require(content.focusedPane === fixture.pane)
        let shown = docked ? try #require(content.pane(for: 2)) : fixture.pane
        #expect(Self.run(action, in: fixture) == nil)
        #expect(Self.thisMacsTrees(services).isEmpty, "the pane's folder opened as a path on this Mac")
        let keys = services.pages.keys(of: .files)
        #expect(keys.map { trees.title(for: $0) } == ["project"])
        #expect(services.pages.tabIDs(in: shown.paneKey) == keys, "the tree opened in another pane")
        // Only a tree of this Mac keeps a bare path as its route.
        #expect(keys.allSatisfy { trees.route(for: $0)?.hasPrefix("/") != true }, "the tree reads this Mac")
    }

    @Test(arguments: actions, Refused.allCases)
    func aPaneWhoseFolderCannotShowIsRefused(_ action: String, _ refused: Refused) throws {
        let (fixture, reason) = switch refused {
        case .offline: (try Self.fixture(connected: false), WorkspaceVerbStrings.machineNotConnected)
        case .servesNoFiles: (try Self.fixture(capabilities: []), RemoteFilePageFiles.remoteNoFiles("Move VM"))
        case .namesNoFolder: (try Self.fixture(cwd: nil), RefusalStrings.noWorkingDirectory)
        }
        defer { fixture.close() }
        #expect(Self.run(action, in: fixture) == reason)
        #expect(Self.thisMacsTrees(fixture.services).isEmpty)
        #expect(fixture.services.pages.keys(of: .files).isEmpty)
    }

    /// A Chief server on this Mac has this Mac's folders. Another Mac of the account is reached at a socket here too,
    /// but its folders are its own.
    @Test(arguments: actions, [true, false])
    func onlyAServerOnThisMacOpensThisMacsFolder(_ action: String, _ onThisMac: Bool) throws {
        let fixture = try Self.fixture()
        defer { fixture.close() }
        let services = fixture.services, controller = fixture.controller, socket = "/private/tmp/cn-files-pane.sock"
        let reach = try onThisMac ? ServerReach.localChief(homeID: "abcd1234", socket: socket, name: "Chief")
            : ServerReach.signedInMachine(daemonID: "studio", socket: socket, name: "Studio")
        let server = ServerMachineSession(reach: reach, binary: nil, paths: SSHPaths(root: fixture.root), environment: { [:] },
                                          localIdentity: { nil }, mainWork: services.mainWork)
        services.machines.add(server)
        Self.fill(server.daemon, [Self.workspace("server-files", ["/opt/project"])])
        Self.show("server-files", in: controller)
        try #require(controller.focusedPane?.daemon === server.daemon)
        #expect(Self.run(action, in: fixture) == (onThisMac ? nil : RemoteFilePageFiles.remoteNoFiles("Studio")))
        #expect(Self.thisMacsTrees(services) == (onThisMac ? ["/opt/project"] : []))
        #expect(services.pages.keys(of: .files).isEmpty, "a machine's tree opened")
    }

    /// A machine's Files tab in front in a pane of a machine names its folder there only when it is that machine's own: moved
    /// from another machine's workspace, its path is not one of the pane's machine, whose terminal beside it decides.
    @Test(arguments: actions, [true, false])
    func aFilesTabNamesItsFolderOnlyOnItsOwnMachine(_ action: String, _ itsOwn: Bool) throws {
        let fixture = try Self.fixture()
        defer { fixture.close() }
        let services = fixture.services, machine = fixture.pane.daemon
        var workspace = Self.workspace("cloud-files", [nil, "/home/cmux/project"])
        workspace.screens[0].panes[0].tabs[0] = Self.filesTab(on: itsOwn ? machine.machineID : "ssh-elsewhere", surface: 1)
        Self.fill(machine, [workspace], session: Self.machineSession, capabilities: ["fs-v1"])
        try #require(fixture.controller.focusedPane?.selectedTab?.page == InternalPageID.files.rawValue)
        let before = services.pages.keys(of: .files)
        #expect(Self.run(action, in: fixture) == nil)
        let opened = services.pages.keys(of: .files).filter { !before.contains($0) }
        #expect(opened.map { services.viewers.fileTrees.title(for: $0) } == [itsOwn ? "other" : "project"])
    }

    /// A named pane of this Mac whose selected tab has no folder opens its last terminal's, else home: never the focused
    /// pane's, which can be a path on another machine.
    @Test(arguments: [true, false], ["/opt/named", nil] as [String?])
    func aNamedPaneOfThisMacOpensItsOwnFolder(_ machineFocused: Bool, _ folder: String?) throws {
        let fixture = try Self.fixture()
        defer { fixture.close() }
        let services = fixture.services, controller = fixture.controller
        Self.fill(services.daemon, [Self.workspace("mac-files", ["/opt/focused"]), Self.workspace("named-files", id: 2, [nil, folder])])
        if !machineFocused { Self.show("mac-files", in: controller) }
        let other = services.windows.makeController(for: WindowRegistry.Window(id: "named-window"))
        defer { other.teardown(); other.window?.close() }
        Self.show("named-files", in: other)
        services.keyWindowSource = { [weak controller] in controller?.window }
        try #require(services.windows.active?.focusedPane?.daemon.isLocal == !machineFocused)
        let named = try #require(other.focusedPane)
        #expect(Self.run("palette.openFilesPane", target: named, in: fixture) == nil)
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        #expect(Self.thisMacsTrees(services) == [folder ?? home])
    }

    /// Whoever sends the run (the CLI, an agent's or a script's CLI, MCP, a cmux app), its `path` is a folder of this Mac,
    /// where they all run; with a named pane, a folder of that pane's machine.
    @Test(arguments: ["cli", "script", "mcp", "app"], [true, false])
    func aPathIsThisMacsUnlessTheRunNamesAPane(_ caller: String, _ namesPane: Bool) throws {
        let fixture = try Self.fixture()
        defer { fixture.close() }
        let services = fixture.services
        #expect(Self.run("palette.openFilesPane", target: namesPane ? fixture.pane : nil, path: "/opt/src",
                         origin: ActionOrigin(rawValue: caller) ?? .script, app: caller == "app" ? "example.app" : nil, in: fixture) == nil)
        #expect(Self.thisMacsTrees(services) == (namesPane ? [] : ["/opt/src"]))
        #expect(services.pages.keys(of: .files).map { services.viewers.fileTrees.title(for: $0) } == (namesPane ? ["src"] : []))
    }

    /// The trailing space in the terminal's directory distinguishes two real siblings.
    @Test(arguments: actions)
    func aRemoteTerminalKeepsItsExactFolderAfterRestore(_ action: String) async throws {
        let fixture = try Self.fixture()
        defer { fixture.close() }
        let services = fixture.services, machine = fixture.pane.daemon, trees = services.viewers.fileTrees
        let root = fixture.root.standardizedFileURL
        let remote = root.appending(path: "remote")
        func file(_ name: String) -> URL { remote.appending(path: name).appending(path: "same.txt") }
        for name in ["project", "project "] {
            try FileManager.default.createDirectory(at: remote.appending(path: name), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: root.appending(path: name), withIntermediateDirectories: true)
            try Data("local".utf8).write(to: root.appending(path: name).appending(path: "same.txt"))
            try Data(name.utf8).write(to: file(name))
        }
        let cwd = root.appending(path: "project ").path
        try await Self.serve(cwd: cwd, on: machine, siblings: root)
        defer { machine.shutdownConnection() }
        let ref = RemoteTerminalRef(sessionID: Self.machineSession, terminalID: "t1", sessionName: "Move VM")
        services.remoteTerminals.remember(ref, resource: "term_1")
        var workspace = Self.workspace("mac-files", [nil])
        workspace.screens[0].panes[0].tabs[0].kind = .remoteTerminal
        workspace.screens[0].panes[0].tabs[0].remote = ref
        Self.fill(services.daemon, [workspace])
        Self.show("mac-files", in: fixture.controller)
        var refusal: String?
        let work = services.registry.capturingWork { refusal = Self.run(action, in: fixture) }
        for task in work { if let failure = await task.value { refusal = failure.message } }
        try #require(refusal == nil)
        #expect(Self.thisMacsTrees(services).isEmpty)
        let route = try #require(services.pages.keys(of: .files).first.flatMap { trees.route(for: $0) })
        let key = UUID().uuidString
        trees.restore(route, for: key, in: services.daemon.store, local: true)
        defer { trees.tabClosed(key) }
        let page = try #require(trees.makeView(for: key, in: nil) as? PageWebView)
        #expect(trees.route(for: key) == route)
        let read = await page.router.handle(["t": "call", "id": 1, "op": "cmux.files.read", "params": ["path": "same.txt"]])
        #expect(read["value"]?["text"]?.stringValue == "project ")
        let hash = try #require(read["value"]?["hash"]?.stringValue)
        let saved = await page.router.handle(["t": "call", "id": 2, "op": "cmux.files.save",
                                              "params": ["path": "same.txt", "text": "changed", "baseHash": .string(hash)]])
        #expect(saved["t"] == "ok")
        #expect(try Data(contentsOf: file("project ")) == Data("changed".utf8))
        #expect(try Data(contentsOf: file("project")) == Data("project".utf8))
        for name in ["project", "project "] {
            #expect(try Data(contentsOf: root.appending(path: name).appending(path: "same.txt")) == Data("local".utf8))
        }
    }

    @Test func anUntargetedTypedPathStillTrimsSpacesOnThisMac() throws {
        let fixture = try Self.fixture()
        defer { fixture.close() }
        #expect(Self.run("palette.openFilesPane", path: "  /opt/src  ", in: fixture) == nil)
        #expect(Self.thisMacsTrees(fixture.services) == ["/opt/src"])
        #expect(fixture.services.pages.keys(of: .files).isEmpty)
    }

    /// A terminal, chat or Files tab of another machine shown in a workspace of this Mac opens its own folder there, else is
    /// refused: never the folder of this Mac's terminal beside it. A terminal's is its daemon's to tell: no change of folder
    /// has reached its view here.
    @Test(arguments: actions, Elsewhere.allCases)
    func aTabOfAnotherMachineInThisMacsPaneOpensThatMachinesFolder(_ action: String, _ shown: Elsewhere) async throws {
        let fixture = try Self.fixture()
        defer { fixture.close() }
        let services = fixture.services, machine = fixture.pane.daemon, session = "files-\(UUID().uuidString)"
        services.agentTabs.localHost = "install:this-mac"
        try await Self.serve(cwd: shown == .terminal ? "/home/cmux/other" : nil, on: machine,
                             terminals: shown == .terminalOfLostMachine ? "drop" : shown == .terminalThatIsGone ? "gone" : "answer")
        defer { machine.shutdownConnection() }
        var tab = TabSnapshot(surface: 1, title: "Elsewhere")
        switch shown {
        case .terminal, .terminalWithNoFolder, .terminalThatIsGone, .terminalOfLostMachine, .terminalOfUnknownMachine:
            let ref = RemoteTerminalRef(sessionID: shown == .terminalOfUnknownMachine ? "gone" : Self.machineSession, terminalID: "t1", sessionName: "Move VM")
            (tab.kind, tab.remote) = (.remoteTerminal, ref)
            services.remoteTerminals.remember(ref, resource: "term_1")
        case .chat, .chatOfUnknownMachine:
            tab.kind = .conversation
            tab.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:this-mac", session: session))
            let peer = shown == .chat ? "move-vm.invalid" : "gone.invalid"
            services.agentLanes.lanes[session] = AgentActivityLane(id: session, name: "\(peer)/w", title: "w", peer: peer, parent: nil,
                                                                   state: .idle, since: nil, error: nil)
        case .tree, .treeOfUnknownMachine:
            tab = Self.filesTab(on: shown == .tree ? machine.machineID : "ssh-gone", surface: 1)
        }
        defer { services.agentLanes.lanes[session] = nil }
        var workspace = Self.workspace("mac-files", [nil, "/opt/beside"])
        workspace.screens[0].panes[0].tabs[0] = tab
        Self.fill(services.daemon, [workspace])
        Self.show("mac-files", in: fixture.controller)
        let pane = try #require(fixture.controller.focusedPane), selected = try #require(pane.selectedTab)
        try #require(pane.daemon.isLocal && selected.kind == tab.kind)
        let before = services.pages.keys(of: .files)
        var refusal: String?
        let work = services.registry.capturingWork { refusal = Self.run(action, in: fixture) }
        for task in work { if let failure = await task.value { refusal = failure.message } }
        let reason: String? = switch shown {
        case .terminal, .tree: nil
        case .terminalWithNoFolder, .terminalThatIsGone, .chat: RefusalStrings.noWorkingDirectory
        case .terminalOfLostMachine, .terminalOfUnknownMachine, .chatOfUnknownMachine, .treeOfUnknownMachine: WorkspaceVerbStrings.machineNotConnected
        }
        #expect(refusal == reason)
        #expect(Self.thisMacsTrees(services).isEmpty, "this Mac's folder opened")
        let opened = services.pages.keys(of: .files).filter { !before.contains($0) }
        #expect(opened.map { services.viewers.fileTrees.title(for: $0) } == (reason == nil ? ["other"] : []))
    }

    /// A relaunched Files tab lists its folder on its machine again, whether that machine's daemon or this Mac's kept the tab,
    /// and also when it was drawn before the machine registered. This Mac has a folder at the same path, which only its own
    /// tab reads: not one of a machine the app does not know, nor one whose machine another machine's daemon names.
    @Test(arguments: Kept.allCases)
    func aRelaunchedTreeListsItsFolderOnItsMachine(_ kept: Kept) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "files-kept-\(UUID().uuidString)").standardizedFileURL
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("mac".utf8).write(to: folder.appending(path: "mac.txt"))
        let fixture = try Self.fixture(cwd: folder.path)
        defer { fixture.close(); try? FileManager.default.removeItem(at: folder) }
        let services = fixture.services, machine = fixture.pane.daemon, trees = services.viewers.fileTrees
        #expect(Self.run("palette.openFilesPane", in: fixture) == nil)
        let made = services.pages.keys(of: .files).first.flatMap { trees.route(for: $0) }
        let route = try #require(kept == .folderOfThisMac ? folder.path : made, "the tab keeps no folder for the next launch")
        let registered = try CloudFileRoutingTests.remoteMachine(services, root: fixture.root)
        try await Self.serve(files: kept == .byItsMachine ? route : nil, on: machine)
        try await Self.serve(on: registered.daemon)
        defer { [machine, registered.daemon].forEach { $0.shutdownConnection() } }
        if [.byThisMacOfAGoneMachine, .byThisMacBeforeItsMachine].contains(kept) { _ = services.machines.removeSSH(machine.machineID) }
        let store = switch kept {
        case .byItsMachine: machine.store
        case .byAnotherMachine: DaemonStore()
        case .byThisMac, .byThisMacOfAGoneMachine, .byThisMacBeforeItsMachine, .folderOfThisMac: services.daemon.store
        }
        if kept != .byItsMachine {
            var tab = TabSnapshot(surface: 90, kind: .conversation, title: "Files")
            tab.conversation = ConversationTabRef(page: InternalPageID.files.rawValue, route: route)
            var workspace = Self.workspace("kept-files", id: 9, [nil])
            workspace.screens[0].panes[0].tabs = [tab]
            store.apply(snapshot: DaemonTree(workspaces: [workspace]))
        }
        let restored = try #require(store.tab(surface: 90))
        let view = try #require(services.pages.view(forStoreTab: restored, in: store, local: store === services.daemon.store, window: nil))
        let page = try #require(view.content as? PageWebView)
        if kept == .byThisMacBeforeItsMachine {
            #expect(await Self.listed(page) == nil)
            #expect(await !Self.reads("mac.txt", page), "a machine's tree read this Mac's file")
            services.machines.add(registered)
        }
        let expected: [String]? = switch kept {
        case .byItsMachine, .byThisMac, .byThisMacBeforeItsMachine: ["machine.txt"]
        case .byThisMacOfAGoneMachine, .byAnotherMachine: nil
        case .folderOfThisMac: ["mac.txt"]
        }
        #expect(await Self.listed(page) == expected)
        #expect(await Self.reads("mac.txt", page) == (kept == .folderOfThisMac), "a machine's tree read this Mac's file")
        #expect(trees.route(for: view.key) == (kept == .byAnotherMachine ? nil : route), "the next relaunch loses the folder")
        if kept != .folderOfThisMac { // a new name: this Mac refuses to replace a file unread, but would write this one
            #expect(await !Self.call("cmux.files.save", path: "new.txt", page).answered)
            #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "new.txt").path), "a machine's tree saved on this Mac")
        }
    }

    /// The daemon keeps the route a tab is made with: a Files or Find tab of this Mac made without its folder comes back on home.
    /// So does one of a folder the daemon refuses as a route, over 4096 bytes or with a control character: with that route it
    /// would refuse the tab.
    @Test(arguments: actions + ["find"], Folder.allCases)
    func aTabOfThisMacIsMadeWithItsFolderForTheNextLaunch(_ action: String, _ folder: Folder) async throws {
        let opened = switch folder {
        case .plain: "/opt/project"
        case .withLineBreak: "/opt/line\nbreak"
        case .tooLong: "/" + String(repeating: "a", count: 4096)
        }
        let fixture = try CloudFileRoutingTests.fixture(localPane: true)
        defer { fixture.close() }
        let services = fixture.services, context = AppActionContext(services: services)
        FilesPaneHandlers.bind(into: services.registry, context: context)
        SidebarHandlers.bind(into: services.registry, context: context)
        let find = services.fileExplorers.findPanes, finds = action == "find"
        let pages: any InternalPageProvider = finds ? find : services.viewers.filesPanes
        Self.fill(services.daemon, [Self.workspace("cloud-files", [opened])], capabilities: ["page-tabs-v1", "page-tab-route-v1"])
        var routes: [String?] = []
        services.pages.createStoreTab = { _, _, _, route, _, _ in
            routes.append(route)
            return (PageTabCreated(key: "files-tab", surface: 90), nil)
        }
        let work = services.registry.capturingWork {
            // Open Find as Pane takes the folder of the tab on screen, and no pane is laid out here.
            if finds { #expect(throws: Never.self) { try find.open(folder: URL(fileURLWithPath: opened, isDirectory: true), focus: false) } }
            else { #expect(Self.run(action, in: fixture) == nil) }
        }
        for task in work { #expect(await task.value == nil) }
        #expect(routes == [folder == .plain ? opened : nil], "the daemon refuses the tab, or its folder is lost")
        let back = LocalPageTab.makeKey(pages.page)
        pages.restore(routes.first.flatMap { $0 } ?? "", for: back)
        #expect(pages.route(for: back) == (folder == .plain ? opened : nil))
    }

    /// The names `page` lists in its folder, nil when it lists nothing.
    private static func listed(_ page: PageWebView) async -> [String]? { await call("cmux.files.list", path: "", page).names }

    private static func reads(_ path: String, _ page: PageWebView) async -> Bool { await call("cmux.files.read", path: path, page).answered }

    /// Asks again when the page reloaded meanwhile, as its new document does: a machine that connects reloads its unlisted trees.
    private static func call(_ op: String, path: String, _ page: PageWebView) async -> (answered: Bool, names: [String]?) {
        while true {
            let reply = await page.router.handle(["t": "call", "id": 1, "op": .string(op), "params": ["path": .string(path), "text": "changed"]])
            guard reply["code"] == "cmux.op.cancelled" else {
                return (reply["t"] == "ok", reply["value"]?["entries"]?.arrayValue?.compactMap { $0["name"]?.stringValue })
            }
        }
    }

    /// Connects `machine` to a stand-in session host (never a real daemon): `machine.txt` in every folder, terminals in `cwd`,
    /// and in its tree one Files tab on the route `files`, else nothing. Asked of a terminal it can say that it is "gone" or
    /// "drop" the link instead.
    private static func serve(cwd: String? = nil, files: String? = nil, on machine: DaemonService, terminals: String = "answer", siblings: URL? = nil) async throws {
        let script = #"""
        import json, sys
        from pathlib import Path
        root = Path(sys.argv[5])
        targets = {str(root / name / "same.txt"): root / "remote" / name / "same.txt"
                   for name in ("project", "project ")} if sys.argv[5] else {}
        print('{"ok":true}', file=sys.stderr, flush=True)
        tab = {'surface': 90, 'kind': 'conversation', 'title': 'Files', 'conversation': {'page': 'files', 'route': sys.argv[3]}}
        screen = {'id': 9, 'layout': {'type': 'leaf', 'pane': 9}, 'panes': [{'id': 9, 'tabs': [tab]}]}
        workspaces = [{'id': 9, 'key': 'kept-files', 'name': 'Files', 'screens': [screen]}] if sys.argv[3] else []
        for line in sys.stdin:
            frame = json.loads(line)
            if frame.get('operation') == 'terminal.get' and sys.argv[4] == 'drop':
                sys.exit()
            if frame.get('operation') == 'terminal.get' and sys.argv[4] == 'gone':
                error = {'code': 'selector.not_found', 'message': 'no such terminal'}
                print(json.dumps({'id': frame['id'], 'ok': False, 'error': error}), flush=True)
                continue
            reply = {'data': {'workspaces': workspaces} if frame.get('cmd') == 'list-workspaces' else {}}
            if frame.get('operation') == 'git.files.list':
                reply = {'result': {'entries': [{'name': 'machine.txt', 'kind': 'file'}], 'truncated': False}}
            elif frame.get('operation') == 'terminal.get':
                reply = {'result': {'id': 'term_1', 'cwd': sys.argv[2] or None}}
            elif targets and frame.get('cmd') == 'fs.stat':
                reply = {'data': {'kind': 'file' if frame['path'] in targets else 'dir', 'revision': 'initial'}}
            elif frame.get('path') in targets and frame.get('cmd') == 'fs.read':
                text = targets[frame['path']].read_text()
                reply = {'data': {'text': text, 'size': len(text), 'truncated': False}}
            elif frame.get('path') in targets and frame.get('cmd') == 'fs.write':
                assert frame['expected'] == 'initial' and frame['no_follow']
                targets[frame['path']].write_text(frame['text'])
                reply = {'data': {'entry': {'revision': 'saved'}}}
            elif frame.get('cmd') == 'identify':
                reply = {'data': {'app': 'cmux-tui', 'protocol': 12, 'generation': 'files-pane', 'pid': 4242,
                                  'registry_id': 'move-vm', 'capabilities': json.loads(sys.argv[1])}}
            print(json.dumps({'id': frame.get('id'), 'ok': True} | reply), flush=True)
        """#
        let filesCapabilities = siblings == nil ? ["fs-v1"] : ["fs-v1", "fs-read-nofollow-v1", "fs-write-nofollow-v1"]
        let capabilities = String(decoding: try JSONEncoder().encode(DaemonCapability.required + filesCapabilities), as: UTF8.self)
        let endpoint = DaemonEndpoint(socketPath: "/tmp/cmux-files-pane-\(UUID().uuidString).sock", bridge: .fakePython(["-c", script, capabilities, cwd ?? "", files ?? "", terminals, siblings?.path ?? ""]))
        machine.start(makeConnection: { DaemonConnection(endpoint: endpoint, configuration: .init(requiredCapabilities: [], terminalEnvironment: nil)) })
        // Its tree comes after the handshake and replaces what the store held.
        let keys: [WorkspaceKey?] = files == nil ? [] : ["kept-files"]
        try await PasswordManagerRouteTests.until({ machine.startup == .connected && machine.store.workspaces.map(\.key) == keys },
                                                  report: { "the stand-in session host never connected" })
    }

    /// ``CloudFileRoutingTests/fixture(localPane:)`` with its terminal in `cwd`, on a machine that serves `capabilities`;
    /// `docked`: in a chat's dock column, with pane 2 beside it.
    private static func fixture(capabilities: [String] = ["fs-v1"], cwd: String? = "/home/cmux/project",
                                connected: Bool = true, docked: Bool = false) throws -> CloudFileRoutingTests.Fixture {
        let fixture = try CloudFileRoutingTests.fixture()
        FilesPaneHandlers.bind(into: fixture.services.registry, context: AppActionContext(services: fixture.services))
        fill(fixture.pane.daemon, [workspace("cloud-files", [cwd], docked: docked)], session: machineSession, capabilities: capabilities, connected: connected)
        return fixture
    }

    /// The Files tab of `/home/cmux/other` on `machine`, as its daemon keeps it.
    private static func filesTab(on machine: String, surface: SurfaceID) -> TabSnapshot {
        var tab = TabSnapshot(surface: surface, kind: .conversation, title: "Files")
        tab.conversation = ConversationTabRef(page: InternalPageID.files.rawValue, route: #"{"machine":"\#(machine)","root":"/home/cmux/other"}"#)
        return tab
    }

    /// A workspace whose pane `id` holds a terminal in each of `folders`, the first selected.
    private static func workspace(_ key: WorkspaceKey, id: UInt64 = 1, _ folders: [String?], docked: Bool = false) -> WorkspaceSnapshot {
        let tabs = folders.enumerated().map { TabSnapshot(surface: .init(rawValue: id + 10 * UInt64($0)), title: "Terminal", cwd: $1) }
        var panes = [PaneSnapshot(id: .init(rawValue: id), tabs: tabs)], columns: [ColumnSnapshot] = []
        if docked {
            panes.append(PaneSnapshot(id: 2, tabs: [TabSnapshot(surface: 2, title: "Terminal")]))
            columns = [ColumnSnapshot(id: 10, width: 0.3, layout: .leaf(1), dock: DockSnapshot(edge: .left, role: .agentChat)),
                       ColumnSnapshot(id: 11, width: 1, layout: .leaf(2))]
        }
        let screen = ScreenSnapshot(id: .init(rawValue: id), layout: .leaf(.init(rawValue: id)), columns: columns, panes: panes)
        return WorkspaceSnapshot(id: .init(rawValue: id), key: key, name: "Files", screens: [screen])
    }

    private static func fill(_ daemon: DaemonService, _ workspaces: [WorkspaceSnapshot], session: String? = nil,
                             capabilities: [String] = [], connected: Bool = true) {
        let identity = DaemonIdentity(capabilities: capabilities, registryID: session, generation: "files-pane-on-machine")
        daemon.store.noteHandshake(identity)
        if connected { daemon.store.connectionState = .connected(identity) }
        daemon.store.apply(snapshot: DaemonTree(workspaces: workspaces))
    }

    private static func show(_ workspace: String, in controller: WindowController) {
        let services = controller.services
        services.windows.registry.provisional[controller.state.id] = [workspace]
        services.windows.select(workspace, in: controller.state)
        controller.showWorkspace(requested: controller.state.workspaceID)
    }

    /// Runs `action` as the CLI does, on `target` and with `path` when it names them; returns why it refused.
    private static func run(_ action: String, target: PaneController? = nil, path: String? = nil, origin: ActionOrigin = .cli,
                            app: String? = nil, in fixture: CloudFileRoutingTests.Fixture) -> String? {
        let registry = fixture.services.registry
        var invocation = ActionInvocation(arguments: path.map { ["path": .string($0)] } ?? [:], origin: origin)
        invocation.callerApp = app
        if let target { invocation.arguments["pane"] = .target(ActionTargetRef(kind: .pane, id: target.paneKey)) }
        return registry.reportingRefusal { _ = registry.perform(ActionID(rawValue: action), invocation: invocation) }
    }

    /// The folders of the open trees of this Mac.
    private static func thisMacsTrees(_ services: AppServices) -> [String?] {
        services.pages.keys(of: .filesPane).map { services.viewers.filesPanes.route(for: $0) }
    }
}
