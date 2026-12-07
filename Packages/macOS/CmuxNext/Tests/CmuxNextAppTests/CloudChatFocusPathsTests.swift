import AppKit
import CmuxNextActions
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextCloud
@testable import CmuxNextDaemon
import CmuxNextRemoteLocalhostService
import CmuxNextTabs
import Foundation
import Testing

/// Every way a person opens a terminal or browser from a Cloud chat goes to the chat's Cloud machine, through the one
/// rule (``CloudChatFocus``) and the chat header's route (cmux#57249). User, 2026-11-25: "if we click these buttons or are
/// focused on a cloud chat it should go into the cloud terminal and cloud browser".
@MainActor @Suite(.serialized)
struct CloudChatFocusPathsTests {
    struct Opened: Equatable { var kind: RightColumnPlacement.Kind; var machine: String; var key: String; var typing: String? }
    /// A person's terminal or browser made on the machine where this Mac's own rule placed it (CloudTool): the pane it
    /// lands in or splits, and the split's side (nil: a tab in that pane).
    struct Placed: Equatable { var kind: RightColumnPlacement.Kind; var machine: String; var key: String; var pane: String; var split: String? }

    /// This Mac's pane showing Mac tab `mac-1`, which shows Cloud chat `chat-1` of a Cloud machine in place; every open on
    /// the machine is recorded in `opened` instead of reaching it.
    @MainActor final class Fixture {
        let services: AppServices, session: CloudMachineSession, pane: PaneModel
        var opened: [Opened] = []
        var placed: [Placed] = []
        init() throws {
            services = MachineIconTests.services()
            AppActions.bind(services)
            session = MachineIconTests.cloudMachine(services, id: "vm-focus-\(UUID().uuidString.prefix(8))")
            var mac = TabSnapshot(surface: SurfaceID(rawValue: 1), tabResourceID: "mac-1", kind: .conversation, cwd: "/Users/me")
            mac.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "", session: "s-mac", harness: "claude"))
            let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [mac])])
            let local = services.machines.local
            local.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: "ws-mac", name: "Mac", screens: [screen])]))
            local.store.noteHandshake(DaemonIdentity(capabilities: [DaemonCapability.frontendBrowserTabs.rawValue], generation: "focus-fixture"))
            pane = try #require(local.store.workspaces.first?.screens.first?.panes.first)
            services.agentTabs.frontedChats.front(AgentTabKey(machine: local.machineID, key: "mac-1"),
                                                  with: CloudFrontedChats.Front(machine: session.machineID, key: "chat-1", workspace: "ws-chat"))
            services.agentTabs.frontedChats.openToolOverride = { [unowned self] browser, chat, _, typing in
                opened.append(Opened(kind: browser ? .browser : .terminal, machine: chat.machine, key: chat.key, typing: typing)); return true
            }
            services.agentTabs.frontedChats.placedToolOverride = { [unowned self] browser, chat, pane, split in
                placed.append(Placed(kind: browser ? .browser : .terminal, machine: chat.machine, key: chat.key, pane: pane, split: split)); return true
            }
        }
        func on(_ kind: RightColumnPlacement.Kind, typing: String? = nil) -> [Opened] { [Opened(kind: kind, machine: session.machineID, key: "chat-1", typing: typing)] }
        /// Made on the chat's machine in the fixture's pane: a tab (`split` nil) or the split on side `split`.
        func here(_ kind: RightColumnPlacement.Kind, split: String? = nil, key: String = "chat-1") -> [Placed] {
            [Placed(kind: kind, machine: session.machineID, key: key, pane: pane.id, split: split)]
        }
        func perform(_ id: ActionID, origin: ActionOrigin = .user) {
            _ = services.registry.capturingRefusal { _ = services.registry.perform(id, invocation: ActionInvocation(target: ActionTargetRef(kind: .pane, id: pane.id), origin: origin)) }
        }
    }

    /// New Terminal (`newSurface`): the pane toolbar's >_ button, Ctrl-`, the palette and the menu bar. On the chat's
    /// machine, placed as from a chat on this Mac: a tab in the chat's own pane, never a split carved beside it (the chat
    /// header's Terminal route, which these keys took before and which split right or left by the column it read).
    @Test func newTerminalOpensOnTheChatsMachineWhereALocalChatsWould() throws {
        let f = try Fixture()
        f.perform("newSurface")
        #expect(f.placed == f.here(.terminal))
        #expect(f.opened.isEmpty, "not the chat header's beside-the-chat route")
    }

    /// New Browser (`openBrowser`): the pane toolbar's globe, Cmd-Shift-L, the palette and the menu bar: a browser bound
    /// to the chat's machine, a tab in the chat's own pane as from a chat on this Mac.
    @Test func newBrowserOpensOnTheChatsMachineWhereALocalChatsWould() throws {
        let f = try Fixture()
        f.perform("openBrowser")
        #expect(f.placed == f.here(.browser))
        #expect(f.opened.isEmpty, "not the chat header's beside-the-chat route")
    }

    /// The pane toolbar's buttons themselves (the screenshot's >_ and globe) run those actions on the pane.
    @Test func thePaneToolbarsButtonsOpenOnTheChatsMachine() throws {
        let f = try Fixture()
        let toolbar = PaneToolbar(registry: { [services = f.services] in services.registry }, paneTarget: ActionTargetRef(kind: .pane, id: f.pane.id),
                                  machineID: { [services = f.services] in services.machines.local.machineID })
        _ = f.services.registry.capturingRefusal {
            toolbar.view.onPerform?("newSurface")
            toolbar.view.onPerform?("openBrowser")
        }
        #expect(f.placed == f.here(.terminal) + f.here(.browser))
    }

    /// Split Left and Split Up, and Split Right or Down where no New Tab page opens (a pane not shown): a terminal on the
    /// machine in the split a local one makes, on the side the key names.
    @Test(arguments: [("splitRight", "right"), ("splitDown", "down"), ("splitLeft", "left"), ("splitUp", "up")])
    func terminalSplitsOpenATerminalOnTheChatsMachine(_ id: String, _ side: String) throws {
        let f = try Fixture()
        f.perform(ActionID(rawValue: id))
        #expect(f.placed == f.here(.terminal, split: side))
        #expect(f.opened.isEmpty)
    }

    /// The chat header's Terminal (Split Right or Down asking for a terminal): still a terminal on the machine, in that split.
    @Test(arguments: [("splitRight", "right"), ("splitDown", "down")])
    func theHeadersTerminalOpensOnTheChatsMachine(_ id: String, _ side: String) throws {
        let f = try Fixture()
        var invocation = ActionInvocation(target: ActionTargetRef(kind: .pane, id: f.pane.id), origin: .user)
        invocation.opensTerminal = true
        _ = f.services.registry.capturingRefusal { _ = f.services.registry.perform(ActionID(rawValue: id), invocation: invocation) }
        #expect(f.placed == f.here(.terminal, split: side))
    }

    /// Cmd-D and Cmd-Shift-D on a Cloud machine's terminal (a remote-terminal tab on this Mac): one split of its pane on
    /// the side the key names, its terminal on that machine, as a local terminal's Cmd-D (no tab made in the pane first,
    /// RemoteTerminalService.openTerminal's one `new-remote-terminal-tab {split}`); Ctrl-` a tab in that pane.
    @Test(arguments: [("splitRight", "right"), ("splitDown", "down"), ("splitLeft", "left"), ("splitUp", "up"), ("newSurface", nil)])
    func aCloudTerminalsKeysSplitOrTabLikeALocalTerminals(_ id: String, _ side: String?) throws {
        let f = try Fixture()
        f.session.daemon.store.noteHandshake(DaemonIdentity(capabilities: [], registryID: "vm-sess-keys", generation: "vm-gen"))
        var remote = TabSnapshot(surface: SurfaceID(rawValue: 3), tabResourceID: "rt-keys", kind: .remoteTerminal)
        remote.remote = RemoteTerminalRef(sessionID: "vm-sess-keys", terminalID: TerminalID(rawValue: "00000000000000000000000000000002"), sessionName: "vm")
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [remote])])
        f.services.machines.local.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: "ws-mac", name: "Mac", screens: [screen])]))
        let pane = try #require(f.services.machines.local.store.workspaces.first?.screens.first?.panes.first)
        _ = f.services.registry.capturingRefusal {
            _ = f.services.registry.perform(ActionID(rawValue: id), invocation: ActionInvocation(target: ActionTargetRef(kind: .pane, id: pane.id), origin: .user))
        }
        #expect(f.placed == [Placed(kind: .terminal, machine: f.session.machineID, key: "", pane: pane.id, split: side)])
        #expect(f.opened.isEmpty)
    }

    /// Cmd-D and Cmd-Shift-D from a Mac tab showing a Cloud chat open the New Tab page, as from any chat (Austin,
    /// 2026-12-02: "it should open the gui chat with whatever is selected's settings"): the tab counts as a chat though
    /// the app keeps no agent record for it and its record names no session, and the page starts on the chat's agent,
    /// model and level with Cloud picked. Nothing is opened on the machine.
    @Test func cmdDFromTheCloudChatOpensTheNewTabPageAsTheChat() throws {
        let f = try Fixture()
        // Exercise the unrecorded-tab fallback even though AgentTabStore.wired(to:) wires lookupScoped to tab.agentSession.
        f.services.agentTabs.lookupScoped = { _ in nil }
        let macTab = try #require(f.pane.tabs.first)
        #expect(!f.services.agentTabs.isAgentTab("mac-1"))
        #expect(NewTabKind.of("mac-1", tab: macTab, services: f.services) == .agent, "a Cloud chat's Mac tab is a chat, not a terminal")
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8))
        let controller = PaneController(pane: f.pane, daemon: f.services.machines.local, layoutPaneID: LayoutPaneID(f.pane.id),
                                        services: f.services, state: WindowState(record: record))
        defer { controller.teardown() }
        controller.syncStripFromStore()
        // Before the chat's page said what it runs: the agent its tab names, on Cloud.
        AgentChatStartPicks.shared.note(nil, tab: "chat-1")
        #expect(NewTabPage.startAs(from: controller) == AgentChatStartPick(harness: "claude", place: .cloud))
        // The chat's page sends its agent, model and level (chatStartPick.ts); the Mac tab reads the Cloud chat's.
        AgentChatStartPicks.shared.note(AgentChatStartPick(harness: "codex", model: "gpt-6.2-sol", effort: "xhigh", place: .cloud), tab: "chat-1")
        defer { AgentChatStartPicks.shared.note(nil, tab: "chat-1") }
        #expect(NewTabPage.startAs(from: controller) == AgentChatStartPick(harness: "codex", model: "gpt-6.2-sol", effort: "xhigh", place: .cloud))
        #expect(f.opened.isEmpty)
    }

    /// Split Browser Right / Down: a browser bound to the chat's machine in the split a local browser's takes (the one
    /// tool-split rule), on the side the key names, never the chat header's route beside the chat.
    @Test(arguments: [("splitBrowserRight", "right"), ("splitBrowserDown", "down")])
    func splitBrowsersOpenOnTheChatsMachineInTheirSplit(_ id: String, _ side: String) throws {
        let f = try Fixture()
        f.perform(ActionID(rawValue: id))
        #expect(f.placed == f.here(.browser, split: side))
        #expect(f.opened.isEmpty)
    }

    /// The chat header's Preview (an agent's browser beside its chat, taking the focus) from a Cloud chat shown here: the
    /// tab a local chat's Preview opens beside it, its page bound to the chat's machine, never this Mac's localhost.
    @Test func theHeadersPreviewOpensOnTheChatsMachine() async throws {
        _ = NSApplication.shared
        let f = try Fixture()
        // Shown in a window: the Preview opens beside the chat in its shown pane (TabLifecycle.newBrowser's `beside`).
        f.services.windows.ordersWindowsIn = false
        let store = f.services.machines.local.store
        if let identity = store.identity { store.connectionState = .connected(identity) }
        let window = try #require(f.services.windows.openWindow(workspaces: ["ws-mac"], frame: CGRect(x: 200, y: 200, width: 1100, height: 720)))
        defer { window.teardown(); window.window?.close() }
        for _ in 0..<200 where f.services.paneController(for: f.pane) == nil { try await Task.sleep(for: .milliseconds(10)) }
        try #require(f.services.paneController(for: f.pane) != nil, "the window never showed the chat's pane")
        var invocation = ActionInvocation(target: ActionTargetRef(kind: .tab, id: "mac-1"), origin: .user)
        invocation.besideCaller = true
        invocation.besideTakesFocus = true
        _ = f.services.registry.capturingRefusal { _ = f.services.registry.perform("openBrowser", invocation: invocation) }
        #expect(f.placed == f.here(.browser))
    }

    /// The New Tab page opened from the chat: its Terminal pick runs or types its text on the machine, its Browser pick
    /// (blank, web URL, localhost or search) opens a browser bound to the machine; internal pages and agent picks stay local.
    @Test func theNewTabPagesPicksOpenOnTheChatsMachine() throws {
        let f = try Fixture()
        let chat = AgentTabKey(machine: f.session.machineID, key: "chat-1")
        var closed = 0
        func pick(_ kind: AgentPaneTabKind, _ text: String, run: Bool = true, keep: Bool = false, picked: Bool = true) -> Bool {
            NewTabPage.opensOnCloud(AgentPaneOpenTab(kind: kind, text: text, run: run, keep: keep, picked: picked), chat: chat, services: f.services, close: { closed += 1 })
        }
        #expect(pick(.terminal, "ls"))
        #expect(pick(.terminal, "git st", run: false))
        #expect(pick(.browser, ""))
        #expect(pick(.browser, "example.com"))
        #expect(!pick(.browser, "cmux://settings"), "internal pages keep local routing")
        #expect(!pick(.agent, "hi"))
        #expect(!pick(.terminal, "claude /login", keep: true), "the page's harness Sign In acts on this Mac's harness")
        #expect(!pick(.terminal, "npm i -g @openai/codex", picked: false), "so do its Install, Log In and Reauthenticate")
        #expect(!pick(.terminal, "echo cmux-vnc://pair?room=r"), "a pairing link is refused, never typed on the machine")
        #expect(f.opened == f.on(.terminal, typing: "ls\n") + f.on(.terminal, typing: "git st") + f.on(.browser) + f.on(.browser))
        #expect(closed == 4, "the page closes once its pick opened on the machine")
    }

    /// A Cloud browser tab shows only the cloud icon in the tab strip (never the VM's lease text) and no chip in the omnibar;
    /// opening a browser from a Cloud VM remote terminal or Cloud-bound browser tab targets that same VM.
    @Test func cloudBrowserTabUsesCloudIconOnlyAndRoutesFromVmTabs() throws {
        let f = try Fixture()
        // Tab bindings are kept in the standard defaults (RemoteLocalhostService.boundDefaultsKey), which outlive the test
        // process: a fixed "br-child" was still bound by an earlier run on the same host, so the inherit was refused.
        let run = UUID().uuidString.prefix(8), cloudTab = "br-cloud-\(run)", childTab = "br-child-\(run)"
        f.session.daemon.store.noteHandshake(DaemonIdentity(capabilities: [DaemonCapability.loopbackForward.rawValue], registryID: "vm-sess-1", generation: "vm-gen"))
        let browserTab = TabSnapshot(surface: SurfaceID(rawValue: 2), tabResourceID: .init(rawValue: cloudTab), kind: .browser,
                                     url: "http://localhost:9900", browserEngine: "cef")
        var remoteTerm = TabSnapshot(surface: SurfaceID(rawValue: 3), tabResourceID: "rt-cloud", kind: .remoteTerminal)
        remoteTerm.remote = RemoteTerminalRef(sessionID: "vm-sess-1", terminalID: TerminalID(rawValue: "00000000000000000000000000000001"), sessionName: "vm")
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [browserTab, remoteTerm])])
        f.services.machines.local.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: "ws-mac", name: "Mac", screens: [screen])]))
        let pageMarker = NSObject()
        f.services.remoteLocalhost.expectPage(pageMarker, machine: f.session.machineID)
        f.services.remoteLocalhost.adoptPage(pageMarker, key: cloudTab)

        // Tab strip gets the cloud icon (not the VM lease name) and omnibar gets no chip.
        let model = try #require(f.services.machines.local.store.tab(id: cloudTab))
        var item = TabItem(id: StripTabID(cloudTab), title: "Directory listing")
        CloudFrontedChats.applyBrowserBadge(for: model, daemon: f.services.machines.local, workspace: "ws-mac", engine: .cef, to: &item, services: f.services)
        #expect(item.machineBadgeIcon == .cloud)
        #expect(f.services.browserMachineBadge(key: cloudTab, url: URL(string: "http://localhost:9900")) == nil)

        // Child tabs opened from a Cloud-bound browser inherit the VM binding.
        #expect(f.services.remoteLocalhost.inheritBinding(from: cloudTab, to: childTab))
        #expect(f.services.remoteLocalhost.boundMachine(ofTab: childTab) == f.session.machineID)

        // Both a Cloud-bound browser tab and a Cloud VM remote terminal resolve to that VM.
        let termModel = try #require(f.services.machines.local.store.tab(id: "rt-cloud"))
        #expect(CloudFrontedChats.cloudChat(shownBy: model, services: f.services) == AgentTabKey(machine: f.session.machineID, key: ""))
        #expect(CloudFrontedChats.cloudChat(shownBy: termModel, services: f.services) == AgentTabKey(machine: f.session.machineID, key: ""))
    }

    /// A native New Tab page opened from a Cloud chat records its page origin so `cloudChat(showingPage:)` resolves to
    /// that chat for person-initiated opens; scripts, placed opens, and pages from no Cloud chat stay unchanged.
    @Test func aNativeNewTabPageFromTheChatResolvesPageOriginToTheChatsMachine() throws {
        let f = try Fixture()
        let page = "local-page:nativeNewTab:\(UUID().uuidString)" // an app-only page, in no daemon's tree
        let chat = AgentTabKey(machine: f.session.machineID, key: "chat-1")
        #expect(CloudFrontedChats.cloudChat(showingPage: page, services: f.services) == nil)
        f.services.agentTabs.frontedChats.pageOrigins[page] = chat
        #expect(CloudFrontedChats.cloudChat(showingPage: page, services: f.services) == chat)
        #expect(CloudFrontedChats.cloudChat(showingPage: page, byPerson: false, services: f.services) == nil, "a script keeps its target")
        #expect(CloudFrontedChats.cloudChat(showingPage: page, namesPlace: true, services: f.services) == nil)
    }

    /// A script's open (CLI, MCP), an explicit WebKit browser request, and a pane showing this Mac's own chat stay local.
    @Test func scriptsExplicitWebKitAndThisMacsChatsAreUnchanged() throws {
        let f = try Fixture()
        f.perform("newSurface", origin: .cli)
        _ = f.services.registry.capturingRefusal {
            _ = f.services.registry.perform("openBrowser", invocation: ActionInvocation(target: ActionTargetRef(kind: .pane, id: f.pane.id), arguments: ["engine": .string("webkit")], origin: .user))
        }
        #expect(f.opened.isEmpty && f.placed.isEmpty)
        f.services.agentTabs.frontedChats.gone(AgentTabKey(machine: f.services.machines.local.machineID, key: "mac-1"))
        f.perform("newSurface")
        f.perform("splitDown")
        #expect(f.opened.isEmpty && f.placed.isEmpty)
    }
}
