import AppKit
import CmuxNextActions
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextLayout
import CmuxNextSettings
import CmuxNextTabs
import Foundation
import Testing

/// With an agent chat alone on its screen, New Terminal Tab (`newSurface`: Ctrl-`, the menu bar, the palette) is a
/// tab in the chat's own pane, matching New Browser Tab (Shift-Cmd-L, #49625); it does not dock the chat or open a
/// split on the right. Only the chat header's Terminal button opens a terminal on the chat's right. Runs the app's
/// actions against a same-tree cmux-tui daemon.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct NewTerminalTabFromALoneChatTests {
    /// One agent chat alone in the window's one pane, focused.
    private struct LoneChat {
        let store: DaemonStore
        let content: WorkspaceContentController
        let pane: PaneController
        let chatID: String

        /// The panes of the chat's workspace.
        var panes: [PaneModel] { store.workspaces.flatMap(\.screens).flatMap(\.panes) }
        /// The pane holding the chat now.
        var chatPane: PaneModel? { panes.first { $0.tabs.contains { $0.id == chatID } } }
        /// The first terminal tab the daemon made (not a stand-in), and its pane.
        var terminal: (tab: TabModel, pane: PaneModel)? {
            for pane in panes { if let tab = pane.tabs.first(where: { $0.kind == .pty && !ProvisionalTab.isProvisional($0.id) }) { return (tab, pane) } }
            return nil
        }

        func describe() -> String {
            panes.map { pane in "\(pane.id): [" + pane.tabs.map { "\($0.kind) \($0.id)" }.joined(separator: ", ") + "]" }.joined(separator: "; ")
        }
    }

    private static func loneChat(_ services: AppServices, _ connection: DaemonConnection, session: String) async throws -> LoneChat {
        let store = services.daemon.store
        let content = try #require(services.windows.active?.workspaceContent)
        let model = try #require(store.workspaces.first?.screens.first?.panes.first)
        let pane = try #require(services.paneController(for: model))
        let terminal = try #require(model.tabs.first?.surface)
        let record = AgentSessionRef(host: AgentSessionRef.host(installID: "cn-lone-chat-terminal"), hostName: "This Mac",
                                     session: session, harness: "claude")
        let chat = try await connection.request(NewConversationTabRequest(agentSession: record, pane: model.handle))
        try await PinnedPageTests.until({ pane.pane.tabs.contains { $0.surface == chat.surface } })
        try await connection.closeTab(terminal)
        try await PinnedPageTests.until({ pane.pane.tabs.count == 1 && pane.pane.tabs.first?.surface == chat.surface })
        let chatID = try #require(pane.pane.tabs.first?.id)
        PaneHandlers.focus(pane.layoutPaneID, in: content)
        try await PinnedPageTests.until({ content.focusedPane === pane })
        // The case under test: a lone chat's placement is `.dockChat`, which New Terminal Tab must not dock.
        #expect(ChatColumnPlacement.resolve(from: pane, services: services) == .dockChat)
        return LoneChat(store: store, content: content, pane: pane, chatID: chatID)
    }

    /// Ctrl-` (no target), the palette's or a tab menu's New Terminal Tab (the chat's tab as target) and the pane
    /// toolbar's terminal button (the pane as target): a new terminal tab next to the chat in its own pane. The chat
    /// does not dock and no pane opens on its right.
    @Test(arguments: ["key", "tab", "pane"])
    func newTerminalTabInALoneChatOpensATabInTheChatsPane(_ via: String) async throws {
        try await PinnedPageTests.withApp { services, connection in
            let lone = try await Self.loneChat(services, connection, session: "chat-lone-new-terminal-\(via)")
            let target: ActionTargetRef? = switch via {
            case "tab": ActionTargetRef(kind: .tab, id: lone.chatID)
            case "pane": ActionTargetRef(kind: .pane, id: lone.pane.paneKey)
            default: nil
            }
            #expect(services.registry.perform("newSurface", invocation: ActionInvocation(target: target, origin: .user)))
            try await PinnedPageTests.until({ lone.terminal != nil }, report: { "no terminal tab (\(via)): \(lone.describe())" })
            let terminal = try #require(lone.terminal)
            #expect(terminal.pane === lone.pane.pane, "the terminal opened in another pane (\(via)): \(lone.describe())")
            #expect(lone.chatPane === lone.pane.pane, "the chat left its pane (docked, \(via)): \(lone.describe())")
            #expect(lone.panes.count == 1, "a pane opened beside the chat (\(via)): \(lone.describe())")
        }
    }

    /// `layout.newPanePlacement: split`: New Terminal Tab from a chat hands the run to the split its placement picks, which
    /// opens the New Tab page from a chat, a browser or the page unless the run asks for a terminal. New Terminal never
    /// said so, so it opened the New Tab page (a text box with a location bar) instead of a terminal.
    @Test func newTerminalTabWithSplitPlacementOpensATerminalNotTheNewTabPage() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let directory = FileManager.default.temporaryDirectory.appending(path: "cn-split-placement-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appending(path: "cmux.json")
            try Data(#"{"layout":{"newPanePlacement":"split"}}"#.utf8).write(to: url)
            let settings = SettingsController(writer: TestSettingsWriter(), registry: services.registry, design: DesignSettings(), fileURL: url,
                                              managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
            await settings.reload()
            services.settings = settings
            try #require(settings.snapshot.newPanePlacement == .split)
            // Wide enough for the placement's split beside the chat.
            try #require(services.windows.active?.window).setFrame(NSRect(x: 0, y: 0, width: 1500, height: 800), display: true)
            let lone = try await Self.loneChat(services, connection, session: "chat-lone-split-placement")
            // Laid out wide enough that the placement splits (PanePlacementRouting.route's `.split`), not a tab here.
            try await PinnedPageTests.until({ (LinkOpener.width(of: lone.pane) ?? 0) >= 2 * RightColumnPlacement.minimumChatWidth },
                                            report: { "the chat's pane is not wide enough to split" })
            let before = Set(lone.panes.flatMap(\.tabs).map(\.id))
            @MainActor func added() -> [TabModel] { lone.panes.flatMap(\.tabs).filter { !before.contains($0.id) && !ProvisionalTab.isProvisional($0.id) } }
            #expect(services.registry.perform("newSurface", invocation: ActionInvocation(origin: .user)))
            try await PinnedPageTests.until({ !added().isEmpty }, report: { "New Terminal Tab opened nothing: \(lone.describe())" })
            #expect(added().allSatisfy { $0.kind == .pty }, "New Terminal Tab opened \(added().map { "\($0.kind)" }), not a terminal: \(lone.describe())")
            #expect(lone.panes.count == 2, "the split placement opened no pane: \(lone.describe())")
        }
    }

    /// The chat header's Terminal button keeps opening the terminal on the chat's right: a pane other than the chat's,
    /// which holds only the chat. For a lone chat the header's tool placement declines and Split Right runs with
    /// `opensTerminal = true`.
    @Test func theHeadersTerminalButtonOpensOnTheChatsRight() async throws {
        try await PinnedPageTests.withApp { services, connection in
            // Wide enough for a split beside the chat (RightColumnPlacement.minimumChatWidth on each side).
            try #require(services.windows.active?.window).setFrame(NSRect(x: 0, y: 0, width: 1500, height: 800), display: true)
            let lone = try await Self.loneChat(services, connection, session: "chat-lone-header-terminal")
            let splits = 2 * RightColumnPlacement.minimumChatWidth
            try await PinnedPageTests.until({ (LinkOpener.width(of: lone.pane) ?? 0) >= splits },
                                            report: { "the chat's pane is not \(Int(splits)) pt wide" })
            let tabs = services.agentTabs
            let actions = AgentChatTabActions(tab: { lone.chatID }, registry: { services.registry },
                                              openTool: { kind, cwd in tabs.openToolScoped?(tabs.tabKey(lone.chatID), kind, cwd) ?? false })
            actions.run("splitRight", cwd: nil)
            try await PinnedPageTests.until({ lone.terminal.map { $0.pane !== lone.chatPane } == true },
                                            report: { "the header's Terminal opened no terminal beside the chat: \(lone.describe())" })
            #expect(lone.panes.count == 2, "\(lone.describe())")
            #expect(lone.chatPane?.tabs.map(\.id) == [lone.chatID], "the chat's pane holds more than the chat: \(lone.describe())")
        }
    }
}
