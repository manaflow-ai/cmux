#if os(iOS)
import CmuxMobileModel
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Agent Chats list's row and top bar (redundant-UI audit chat-19, chat-20, workspaces-16).
///
/// - A row showed a working or needs-you chat's state twice: a green or orange dot and the word
///   "Working" or "Needs you" in its subtitle. The Mac's status marks carry the state alone (its chat
///   rows draw no status word), so the dot stays and line 2 is the folder.
/// - Stop All Agents, a destructive command, sat inside the menu drawn and labelled "Filter", under
///   the Chats/Archived picker. It is the top bar's own button now; Filter keeps only the picker.
@MainActor
@Suite(.serialized) struct AgentChatsTopBarTests {
    static func chat(_ id: String, _ status: String, cwd: String = "/Users/aziz/Development/cmux") -> AgentChatListing {
        AgentChatListing(id: id, title: id, harness: "claude", cwd: cwd, status: status, updatedAt: nil, archived: false)
    }

    // MARK: The row: one indicator for one state

    @Test func aWorkingOrWaitingRowSaysItsStateOnlyWithItsDot() {
        for status in ["running", "waiting"] {
            let words = AgentChatRow.subtitle(Self.chat("a", status))
            #expect(words == "~/Development/cmux", "\(status): \(words)")
            #expect(!words.contains("Working") && !words.contains("Needs you"), "\(status): \(words)")
        }
        #expect(AgentChatRow.status(Self.chat("a", "running")) == .working)
        #expect(AgentChatRow.status(Self.chat("a", "waiting")) == .needsYou)
    }

    @Test func aChatAtRestHasNoDot() {
        for status in ["idle", "ready", "done", ""] {
            #expect(AgentChatRow.status(Self.chat("a", status)) == nil, "\(status)")
        }
        #expect(AgentChatRow.subtitle(Self.chat("a", "idle")) == "~/Development/cmux")
    }

    /// The dot alone tells VoiceOver the state, so the word left the line, not the row.
    @Test func theDotSpeaksTheState() {
        #expect(AgentChatRow.Status.working.rawValue == "Working")
        #expect(AgentChatRow.Status.needsYou.rawValue == "Needs you")
    }

    // MARK: The top bar: Stop All Agents is its own button, Filter only filters

    final class Backend: AgentChatsBackend {
        let chats: [AgentChatListing]
        init(_ chats: [AgentChatListing]) { self.chats = chats }
        func canListAgentChats(on macID: String) -> Bool { true }
        func agentChats(on macID: String, cursor: String?) async throws -> AgentChatPage {
            AgentChatPage(chats: chats, nextCursor: nil)
        }
        func openAgentChat(_ chat: AgentChatListing, in workspace: Workspace) async throws -> WorkspaceTab { throw WorkspaceCreationError("no") }
        func openAgentChatInNewWorkspace(_ chat: AgentChatListing, on macID: String) async throws -> Workspace { throw WorkspaceCreationError("no") }
        func setAgentChatArchived(_ chat: AgentChatListing, archived: Bool, on macID: String) async throws -> AgentChatListing { chat }
        func openChatFolderInTerminal(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab { throw WorkspaceCreationError("no") }
        func stopAgentChat(_ chat: AgentChatListing, on macID: String) async throws {}
    }

    private func settle(_ rounds: Int = 8) {
        for _ in 0..<rounds { RunLoop.current.run(until: Date().addingTimeInterval(0.03)) }
    }

    private func navigationBars(in view: UIView) -> [UINavigationBar] {
        (view as? UINavigationBar).map { [$0] } ?? view.subviews.flatMap(navigationBars)
    }

    private func barItems(in window: UIWindow) -> [UIBarButtonItem] {
        navigationBars(in: window).filter { $0.window != nil && !$0.isHidden }.flatMap { bar in
            (bar.topItem?.trailingItemGroups.flatMap(\.barButtonItems) ?? []) + (bar.topItem?.rightBarButtonItems ?? [])
        }
    }

    private func describe(_ items: [UIBarButtonItem]) -> String {
        items.map { "id=\($0.accessibilityIdentifier ?? "nil") label=\($0.accessibilityLabel ?? "nil") title=\($0.title ?? "nil") enabled=\($0.isEnabled) menu=\($0.menu != nil)" }
            .joined(separator: "; ")
    }

    private func isStopAll(_ item: UIBarButtonItem) -> Bool {
        item.accessibilityIdentifier == "agentChats.stopAll" || item.accessibilityLabel == "Stop All Agents" || item.title == "Stop All Agents"
    }

    private func isFilter(_ item: UIBarButtonItem) -> Bool {
        item.accessibilityIdentifier == "agentChats.filter" || item.accessibilityLabel == "Filter" || item.title == "Filter"
    }

    /// Every action title a menu holds, through its submenus.
    private func titles(_ menu: UIMenu) -> [String] {
        menu.children.flatMap { element -> [String] in
            if let sub = element as? UIMenu { return [sub.title] + titles(sub) }
            if let action = element as? UIAction { return [action.title] }
            if let command = element as? UICommand { return [command.title] }
            return []
        }
    }

    /// The bar over a list of `chats`, loaded first.
    private func host(_ chats: [AgentChatListing]) async -> (UIWindow, AgentChatsModel) {
        let backend = Backend(chats)
        let model = AgentChatsModel(macID: "mac", backend: backend, memory: nil)
        await model.load()
        let page = NavigationStack {
            Color.clear
                .navigationTitle("Agent Chats")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { AgentChatsTopBar.items(model: model, confirmingStopAll: .constant(false)) }
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: page)
        window.makeKeyAndVisible()
        return (window, model)
    }

    @Test(.timeLimit(.minutes(1))) func stopAllAgentsIsItsOwnTopBarButton() async throws {
        let (window, model) = await host([Self.chat("a", "running"), Self.chat("b", "waiting"), Self.chat("c", "idle")])
        defer { window.isHidden = true }
        #expect(model.activeChats.count == 2)
        var items: [UIBarButtonItem] = []
        for _ in 0..<40 where !items.contains(where: isStopAll) {
            settle(1)
            items = barItems(in: window)
        }
        let stop = try #require(items.first(where: isStopAll), "no Stop All Agents in the top bar: \(describe(items))")
        #expect(stop.menu == nil, "Stop All Agents is a menu, not a button: \(describe(items))")
        #expect(stop.isEnabled, "Stop All Agents is off with two chats working: \(describe(items))")
        let filter = try #require(items.first(where: isFilter), "no Filter in the top bar: \(describe(items))")
        #expect(filter !== stop)
        // Filter only filters: the picker, no command. (A menu SwiftUI builds when it opens has no
        // children yet; then the top bar's own button above is the proof.)
        if let menu = filter.menu {
            let inside = titles(menu)
            #expect(!inside.contains("Stop All Agents"), "Stop All Agents is still in Filter: \(inside)")
        }
    }

    @Test(.timeLimit(.minutes(1))) func stopAllAgentsIsOffWhenNothingWorks() async throws {
        let (window, model) = await host([Self.chat("a", "idle"), Self.chat("b", "ready")])
        defer { window.isHidden = true }
        #expect(model.activeChats.isEmpty)
        var items: [UIBarButtonItem] = []
        for _ in 0..<40 where !items.contains(where: isStopAll) {
            settle(1)
            items = barItems(in: window)
        }
        let stop = try #require(items.first(where: isStopAll), "no Stop All Agents in the top bar: \(describe(items))")
        #expect(!stop.isEnabled, "Stop All Agents is on with no chat working: \(describe(items))")
    }
}
#endif
