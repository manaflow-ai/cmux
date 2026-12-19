import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextAppCore
@testable import CmuxNextDaemon
import CmuxNextFocus
import Foundation
import Testing

/// NEW-WORK-INHERITS-CONTEXT: a new terminal or agent chat copies the terminal or chat the person
/// focused last, in its workspace, then (for a workspace with none of its own) in its window.
struct WorkContextTrailTests {
    typealias Entry = WorkContextTrail.Entry

    static func terminal(_ tab: String, _ workspace: String = "w1", window: String = "win1") -> Entry {
        Entry(tab: tab, workspace: workspace, window: window, kind: .terminal)
    }

    static func chat(_ tab: String, _ workspace: String = "w1", window: String = "win1") -> Entry {
        Entry(tab: tab, workspace: workspace, window: window, kind: .chat)
    }

    /// Each tab's folder, as a live lookup would read it.
    static let folders = ["t1": "/repo/a", "t2": "/repo/b", "c1": "/repo/chat", "t9": "/other/x", "tw": "/win2/y"]

    func resolve(_ trail: WorkContextTrail, current: Entry? = nil, workspace: String = "w1", window: String = "win1",
                 hasWork: Bool = true, kinds: Set<WorkContextTrail.Kind> = [.terminal, .chat],
                 folders: [String: String] = Self.folders) -> String? {
        trail.resolve(current: current, workspace: workspace, window: window, workspaceHasWork: hasWork, kinds: kinds) { folders[$0.tab] }
    }

    @Test func theNewestFocusedTerminalOrChatOfTheWorkspaceWins() {
        var trail = WorkContextTrail()
        trail.record(Self.terminal("t1"))
        trail.record(Self.chat("c1"))
        #expect(resolve(trail) == "/repo/chat")
        trail.record(Self.terminal("t2"))
        #expect(resolve(trail) == "/repo/b")
        // Focusing an older tab again makes it the newest.
        trail.record(Self.terminal("t1"))
        #expect(resolve(trail) == "/repo/a")
    }

    @Test func theTabThePersonIsInWinsOverTheTrail() {
        var trail = WorkContextTrail()
        trail.record(Self.terminal("t2"))
        #expect(resolve(trail, current: Self.chat("c1")) == "/repo/chat")
    }

    @Test func aClosedOrFolderlessTabIsSkipped() {
        var trail = WorkContextTrail()
        trail.record(Self.terminal("t1"))
        trail.record(Self.terminal("gone"))
        #expect(resolve(trail) == "/repo/a")
        trail.record(Self.terminal("t2"))
        trail.forget(tab: "t2")
        #expect(resolve(trail) == "/repo/a")
        #expect(!trail.entries.contains { $0.tab == "t2" })
    }

    @Test func anotherWorkspaceIsNoSourceWhileTheWorkspaceHasItsOwnWork() {
        var trail = WorkContextTrail()
        trail.record(Self.terminal("t1"))
        trail.record(Self.terminal("t9", "w2"))
        // w1's own terminal, though w2's was focused later.
        #expect(resolve(trail) == "/repo/a")
        // A workspace with terminals nobody focused yet keeps them (the caller's resolver picks).
        #expect(resolve(trail, workspace: "w3", hasWork: true) == nil)
    }

    @Test func aWorkspaceWithNoWorkOfItsOwnTakesTheWindowsNewest() {
        var trail = WorkContextTrail()
        trail.record(Self.terminal("t1"))
        trail.record(Self.terminal("tw", "w5", window: "win2"))
        // Another window's newer terminal is never a source.
        #expect(resolve(trail, workspace: "w3", hasWork: false) == "/repo/a")
        #expect(resolve(trail, workspace: "w3", window: "win3", hasWork: false) == nil)
    }

    @Test func chatSettingsComeOnlyFromChats() {
        var trail = WorkContextTrail()
        trail.record(Self.chat("c1"))
        trail.record(Self.terminal("t1"))
        #expect(resolve(trail, current: Self.terminal("t2"), kinds: [.chat]) == "/repo/chat")
    }

    @Test func theTrailKeepsOneEntryPerTabUpToItsLimit() {
        var trail = WorkContextTrail()
        for index in 0..<(WorkContextTrail.limit + 10) { trail.record(Self.terminal("t\(index)")) }
        trail.record(Self.terminal("t\(WorkContextTrail.limit + 9)"))
        #expect(trail.entries.count == WorkContextTrail.limit)
        #expect(trail.entries.first?.tab == "t\(WorkContextTrail.limit + 9)")
        #expect(Set(trail.entries.map(\.tab)).count == WorkContextTrail.limit)
    }
}

/// New Tab page workspaces do not block window inheritance (`holdsWork`) and fall back to Ghostty's
/// `working-directory` when the workspace has no terminal tab of its own (`NewTerminalStart.fallbackFolder`).
@MainActor @Suite(.serialized)
struct NewTerminalStartInheritanceTests {
    private static let host = "install:this-mac"

    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static func services() -> AppServices {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current(["CMUX_NEXT_SHOWCASE": "1"]))
        services.agentTabs.localHost = host
        return services
    }

    private static func conversationTab(surface: SurfaceID, session: String? = nil) -> TabSnapshot {
        var tab = TabSnapshot(surface: surface, kind: .conversation, title: "about:blank", url: "about:blank")
        tab.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: host, session: session))
        return tab
    }

    private static func tempDir(_ prefix: String) throws -> String {
        let path = FileManager.default.temporaryDirectory.appending(path: "\(prefix)-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    @Test func newTabPagesDoNotCountAsWorkspaceWork() throws {
        let services = Self.services()
        let livePage = Self.conversationTab(surface: 1)
        let restoredPage = Self.conversationTab(surface: 2)
        let liveChat = Self.conversationTab(surface: 3, session: "session-live")
        let terminal = TabSnapshot(surface: 4, kind: .pty, title: "zsh", cwd: "/tmp")
        let draftedChat = Self.conversationTab(surface: 5)

        services.daemon.store.apply(snapshot: DaemonTree(workspaces: [
            WorkspaceSnapshot(id: 1, key: nil, name: "live-page", screens: [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [livePage])])]),
            WorkspaceSnapshot(id: 2, key: nil, name: "restored-page", screens: [ScreenSnapshot(id: 2, layout: .leaf(2), panes: [PaneSnapshot(id: 2, tabs: [restoredPage])])]),
            WorkspaceSnapshot(id: 3, key: nil, name: "live-chat", screens: [ScreenSnapshot(id: 3, layout: .leaf(3), panes: [PaneSnapshot(id: 3, tabs: [liveChat])])]),
            WorkspaceSnapshot(id: 4, key: nil, name: "terminal", screens: [ScreenSnapshot(id: 4, layout: .leaf(4), panes: [PaneSnapshot(id: 4, tabs: [terminal])])]),
            WorkspaceSnapshot(id: 5, key: nil, name: "drafted-chat", screens: [ScreenSnapshot(id: 5, layout: .leaf(5), panes: [PaneSnapshot(id: 5, tabs: [draftedChat])])]),
        ]))
        let livePageTab = try #require(services.daemon.store.tab(surface: 1))
        let draftedTab = try #require(services.daemon.store.tab(surface: 5))
        let handler = NewTabPageHandler(open: { _, _ in }, jump: { _, _ in }, editShortcut: { _ in })
        services.agentTabs.newTabPages[services.agentTabs.tabKey(livePageTab.id)] = (AgentPaneNewTab(kind: .agent), handler)
        services.agentTabs.unsentDrafts.set("draft", for: draftedTab.id)

        #expect(!services.holdsWork(services.daemon.store.workspaces[0]), "a live New Tab page must not block window inheritance")
        #expect(!services.holdsWork(services.daemon.store.workspaces[1]), "a restored blank New Tab page must not block window inheritance")
        #expect(services.holdsWork(services.daemon.store.workspaces[2]), "a real agent chat workspace holds work")
        #expect(services.holdsWork(services.daemon.store.workspaces[3]), "a terminal workspace holds work")
        #expect(services.holdsWork(services.daemon.store.workspaces[4]), "a tab with an unsent draft holds work")
    }

    @Test func fallbackFolderUsesGhosttyWorkingDirectoryOnlyWhenWorkspaceHasNoTerminal() throws {
        let services = Self.services()
        let page = Self.conversationTab(surface: 1)
        let terminal = TabSnapshot(surface: 2, kind: .pty, title: "zsh", cwd: "/repo/a")
        let browser = TabSnapshot(surface: 3, kind: .browser, title: "docs", url: "https://example.com")

        services.daemon.store.apply(snapshot: DaemonTree(workspaces: [
            WorkspaceSnapshot(id: 1, key: nil, name: "page-only", screens: [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [page])])]),
            WorkspaceSnapshot(id: 2, key: nil, name: "with-terminal", screens: [
                ScreenSnapshot(id: 2, layout: .split(id: nil, resourceID: nil, direction: .right, ratio: 0.5, a: .leaf(2), b: .leaf(3)),
                               panes: [PaneSnapshot(id: 2, tabs: [terminal]), PaneSnapshot(id: 3, tabs: [browser])]),
            ]),
        ]))
        let pagePane = try #require(services.daemon.store.workspaces[0].screens.first?.panes.first)
        let browserPane = try #require(services.daemon.store.workspaces[1].screens.first?.panes.last)

        #expect(NewTerminalStart.fallbackFolder(in: pagePane, on: services.daemon, configuredFolder: { "/Users/test/fun" }) == "/Users/test/fun")
        #expect(NewTerminalStart.fallbackFolder(in: pagePane, on: services.daemon, configuredFolder: { nil }) == nil)
        #expect(NewTerminalStart.fallbackFolder(in: browserPane, on: services.daemon, configuredFolder: { "/Users/test/fun" }) == nil,
                "a workspace with a terminal tab leaves inheritance to the daemon's new_terminal_cwd")
    }

    @Test func aFocusedTerminalWithoutALocalFolderDoesNotReviveTheWorkTrail() throws {
        let services = Self.services()
        let store = services.daemon.store
        func apply(_ cwd: String?) {
            let previous = TabSnapshot(surface: 2, kind: .pty, title: "zsh", cwd: "/tmp")
            let selected = TabSnapshot(surface: 1, kind: .pty, title: "zsh", cwd: cwd)
            let pane = PaneSnapshot(id: 1, tabs: [previous, selected])
            let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])
            store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "work", screens: [screen])]))
        }
        apply("/usr")
        let workspace = try #require(store.workspaces.first)
        let pane = try #require(workspace.screens.first?.panes.first)
        let previous = try #require(store.tab(surface: 2))
        services.workContext.record(WorkContextTrail.Entry(tab: previous.id, workspace: workspace.id, window: "win1", kind: .terminal))
        func inherited() -> String? {
            NewTerminalStart.inherited(besides: store.tab(surface: 1), in: pane, services: services)
        }
        #expect(inherited() == "/usr")
        apply(nil)
        let fallback = try #require(NewTerminalStart.defaultFolder(on: services.daemon))
        #expect(inherited() == fallback, "nil would hand selection back to the daemon")
        apply("/var")
        #expect(inherited() == "/var")
    }

    @Test func firstPageNewTabPropagatesFolderFiltersHomeAndRespectsMountedAgentHome() async throws {
        let services = Self.services()
        let project = try Self.tempDir("first-page")
        let agentHomeBase = try Self.tempDir("agent-home")
        defer {
            try? FileManager.default.removeItem(atPath: project)
            try? FileManager.default.removeItem(atPath: agentHomeBase)
        }

        let page1 = Self.conversationTab(surface: 1)
        let page2 = Self.conversationTab(surface: 2)
        let otherTerminal = TabSnapshot(surface: 3, kind: .pty, title: "zsh", cwd: project)
        services.daemon.store.apply(snapshot: DaemonTree(workspaces: [
            WorkspaceSnapshot(id: 1, key: nil, name: "fresh-project", screens: [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [page1])])]),
            WorkspaceSnapshot(id: 2, key: nil, name: "fresh-home", screens: [ScreenSnapshot(id: 2, layout: .leaf(2), panes: [PaneSnapshot(id: 2, tabs: [page2])])]),
            WorkspaceSnapshot(id: 3, key: nil, name: "other-work", screens: [ScreenSnapshot(id: 3, layout: .leaf(3), panes: [PaneSnapshot(id: 3, tabs: [otherTerminal])])]),
        ]))
        let tab1 = try #require(services.daemon.store.tab(surface: 1))
        let tab2 = try #require(services.daemon.store.tab(surface: 2))
        let otherTab = try #require(services.daemon.store.tab(surface: 3))
        let pane1 = try #require(services.daemon.store.workspaces[0].screens.first?.panes.first)
        if let activeWindow = services.windows.active?.state.id {
            services.workContext.record(WorkContextTrail.Entry(tab: otherTab.id, workspace: services.daemon.store.workspaces[2].id, window: activeWindow, kind: .terminal))
        }

        let madeProject = try #require(services.agentTabs.firstPageNewTab?(project, nil))
        services.agentTabs.newTabPages[services.agentTabs.tabKey(tab1.id)] = madeProject
        services.agentTabs.track(tab1.id, in: services.daemon.store, machine: services.daemon.machineID)
        #expect(madeProject.page.cwd == project)
        #expect(services.agentTabs.terminalFolder(of: tab1.id) == project)

        // A default home folder on page.cwd does not override inheritance or Ghostty fallback.
        let madeHome = try #require(services.agentTabs.firstPageNewTab?(NSHomeDirectory(), nil))
        services.agentTabs.newTabPages[services.agentTabs.tabKey(tab2.id)] = madeHome
        services.agentTabs.track(tab2.id, in: services.daemon.store, machine: services.daemon.machineID)
        #expect(services.agentTabs.terminalFolder(of: tab2.id) == nil)

        // When a mounted view explicitly picked agent-home, terminalFolder stays nil even if newTabPages holds a project folder,
        // and inherited(besides:in:services:) does not pull another workspace's folder.
        let model = AgentPaneModel(host: NoHost())
        model.transport.homeFolder = "/nonexistent-home-\(UUID().uuidString)"
        let home = AgentHome(base: agentHomeBase)
        model.workspaceAgentHome = { AgentHomeFill(home: home, workspace: "w") }
        model.startFolders.resolve = { proposed in AgentPaneStartFolder(kind: .agentHome, cwd: nil, agentHome: proposed) }
        model.transport.gestures.record(click: true)
        _ = await model.respond(to: .useFolder(agentHomeBase + "/w", confirm: false))
        let view = try #require(AgentPaneView(model: model, source: .devServer(URL(string: "http://127.0.0.1:9")!)))
        let scoped = services.agentTabs.tabKey(tab1.id)
        services.agentTabs.views[scoped] = view
        defer { services.agentTabs.views[scoped] = nil }

        #expect(services.agentTabs.pickedAgentHome(of: tab1.id))
        #expect(services.agentTabs.terminalFolder(of: tab1.id) == nil)
        #expect(NewTerminalStart.inherited(besides: tab1, in: pane1, services: services) == nil)
    }

    /// cmux#82720: Cmd-D or Cmd-Shift-D on a New Tab page opens a New Tab page that names the source page's project.
    /// The new page takes the source page's folder, never the trail: for a page with no project folder (its chip shows
    /// the person's default project) the trail named the last focused terminal's folder, so the split's chip named that
    /// project instead. Since #76938 a workspace holding only New Tab pages holds no work and the trail reaches the
    /// window's other workspaces; here the terminal shares the page's workspace, which needs no window to reproduce.
    @Test func aPageSplitFromANewTabPageStartsInThatPagesFolderNotTheTrails() throws {
        let services = Self.services()
        let project = try Self.tempDir("split-source-project")
        let elsewhere = try Self.tempDir("last-focused-terminal")
        defer {
            try? FileManager.default.removeItem(atPath: project)
            try? FileManager.default.removeItem(atPath: elsewhere)
        }
        let projectPage = Self.conversationTab(surface: 1)
        let homePage = Self.conversationTab(surface: 2)
        let focusedTerminal = TabSnapshot(surface: 3, kind: .pty, title: "zsh", cwd: elsewhere)
        let terminal = TabSnapshot(surface: 4, kind: .pty, title: "zsh", cwd: project)
        services.daemon.store.apply(snapshot: DaemonTree(workspaces: [
            WorkspaceSnapshot(id: 1, key: nil, name: "page-project", screens: [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [projectPage])])]),
            WorkspaceSnapshot(id: 2, key: nil, name: "page-and-terminal", screens: [
                ScreenSnapshot(id: 2, layout: .split(id: nil, resourceID: nil, direction: .right, ratio: 0.5, a: .leaf(2), b: .leaf(3)),
                               panes: [PaneSnapshot(id: 2, tabs: [homePage]), PaneSnapshot(id: 3, tabs: [focusedTerminal])]),
            ]),
            WorkspaceSnapshot(id: 3, key: nil, name: "terminal", screens: [ScreenSnapshot(id: 4, layout: .leaf(4), panes: [PaneSnapshot(id: 4, tabs: [terminal])])]),
        ]))
        let projectTab = try #require(services.daemon.store.tab(surface: 1))
        let homeTab = try #require(services.daemon.store.tab(surface: 2))
        let focusedTab = try #require(services.daemon.store.tab(surface: 3))
        let terminalTab = try #require(services.daemon.store.tab(surface: 4))
        // The person last worked in the terminal beside the page: the trail names its folder.
        services.workContext.record(WorkContextTrail.Entry(tab: focusedTab.id, workspace: services.daemon.store.workspaces[1].id, window: "win1", kind: .terminal))
        let handler = NewTabPageHandler(open: { _, _ in }, jump: { _, _ in }, editShortcut: { _ in })
        var inProject = AgentPaneNewTab(kind: .agent)
        inProject.cwd = project
        var folderless = AgentPaneNewTab(kind: .agent)
        folderless.cwd = NSHomeDirectory()
        services.agentTabs.newTabPages[services.agentTabs.tabKey(projectTab.id)] = (inProject, handler)
        services.agentTabs.newTabPages[services.agentTabs.tabKey(homeTab.id)] = (folderless, handler)
        services.agentTabs.track(projectTab.id, in: services.daemon.store, machine: services.daemon.machineID)
        services.agentTabs.track(homeTab.id, in: services.daemon.store, machine: services.daemon.machineID)
        let homePane = try #require(services.daemon.store.workspaces[1].screens.first?.panes.first)
        try #require(NewTerminalStart.inherited(besides: homeTab, in: homePane, services: services) == elsewhere,
                     "setup: the trail names the last focused terminal's folder beside a folderless page")

        // The page in a project: the split's page names that project.
        #expect(NewTabPageMachine(services, selected: projectTab).cwd == project)
        // A page with no project folder: the split's page has none either, so it shows the same default as its
        // source, never the last focused terminal's project.
        let split = NewTabPageMachine(services, selected: homeTab).cwd
        #expect(split == nil, "a split of a folderless New Tab page named \(split ?? "nil"), not the source page's (none)")
        // A terminal's split page keeps the terminal's folder.
        #expect(NewTabPageMachine(services, selected: terminalTab).cwd == project)
    }
}

struct NewTerminalFolderPolicyTests {
    @Test func liveViewFolderWinsOverPageFolder() {
        let folder = NewTerminalFolderPolicy.resolvedAgentTabFolder(
            pickedAgentHome: false,
            viewFolder: "/Users/dev/Projects/cmuxterm-hq",
            pageCwd: "/Users/dev/Projects/cmux"
        )
        #expect(folder == "/Users/dev/Projects/cmuxterm-hq")
    }

    @Test func fallsBackToPageFolderWhenLiveViewHasNoFolderYet() {
        let folder = NewTerminalFolderPolicy.resolvedAgentTabFolder(
            pickedAgentHome: false,
            viewFolder: nil,
            pageCwd: "/Users/dev/Projects/cmuxterm-hq"
        )
        #expect(folder == "/Users/dev/Projects/cmuxterm-hq")
    }

    @Test func explicitAgentHomePickStopsFallbackToPageFolder() {
        let folder = NewTerminalFolderPolicy.resolvedAgentTabFolder(
            pickedAgentHome: true,
            viewFolder: nil,
            pageCwd: "/Users/dev/Projects/cmuxterm-hq"
        )
        #expect(folder == nil)
    }

    @Test func homeAndAgentHomePageFoldersAreDropped() {
        let agentHome = AgentHome(base: "/Users/dev/Library/Application Support/cmux-next/agent-home")
        #expect(
            NewTerminalFolderPolicy.resolvedAgentTabFolder(
                pickedAgentHome: false,
                viewFolder: nil,
                pageCwd: NSHomeDirectory(),
                agentHomes: agentHome
            ) == nil
        )
        #expect(
            NewTerminalFolderPolicy.resolvedAgentTabFolder(
                pickedAgentHome: false,
                viewFolder: nil,
                pageCwd: "/Users/dev/Library/Application Support/cmux-next/agent-home/ws-1",
                agentHomes: agentHome
            ) == nil
        )
    }
}
