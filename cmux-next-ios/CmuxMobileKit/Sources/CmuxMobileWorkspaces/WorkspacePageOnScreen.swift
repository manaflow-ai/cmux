#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileBrowserStream
import CmuxMobileModel
import CmuxTabsKit
import Foundation

/// The workspace page showing now, for code outside it that moves around in it (voice). The page joins as
/// it appears and leaves as it goes.
@MainActor
public final class WorkspacePageOnScreen {
    public static let shared = WorkspacePageOnScreen()

    public private(set) weak var source: WorkspaceTabsSource?
    private var waiting: [UUID: (workspaceID: String, resume: CheckedContinuation<WorkspaceTabsSource?, Never>)] = [:]

    public init() {}

    func appeared(_ source: WorkspaceTabsSource) {
        self.source = source
        for (id, waiter) in waiting where waiter.workspaceID == source.workspaceID {
            waiting[id] = nil
            waiter.resume.resume(returning: source)
        }
    }

    func left(_ source: WorkspaceTabsSource) {
        if self.source === source { self.source = nil }
    }

    /// `workspaceID`'s page once it is on screen; nil when it does not come within `limit`.
    public func page(of workspaceID: String, limit: Duration = .seconds(3)) async -> WorkspaceTabsSource? {
        if let source, source.workspaceID == workspaceID { return source }
        let id = UUID()
        let expiry = Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            self?.waiting.removeValue(forKey: id)?.resume.resume(returning: nil)
        }
        let source = await withCheckedContinuation { waiting[id] = (workspaceID, $0) }
        expiry.cancel()
        return source
    }
}

/// The parts of a workspace page that open, show or scroll, for voice. Nothing here closes, sends,
/// renames or runs anything: `VoiceCommand` is the allowlist these serve.
extension WorkspaceTabsSource {
    public var isGridShown: Bool { gridShown }

    public func showGrid(_ shown: Bool) {
        closeCovers()
        gridRequest = shown
    }

    public func openTabSearch() {
        closeCovers()
        openPalette(.tabs)
    }

    /// Goes to a listed tab, with nothing of the workspace over it. False when it is not listed.
    @discardableResult public func goTo(tab id: String) -> Bool {
        guard tabs.contains(where: { $0.id == id }) else { return false }
        closeCovers()
        activate(id)
        openedTab = id
        return true
    }

    public enum NewTab: String, CaseIterable, Sendable { case terminal, browser, agent }

    /// The kinds of tab + offers here now.
    public var offeredNewTabs: [NewTab] {
        NewTab.allCases.filter { kind in newTabOptions.contains { $0.id == kind.rawValue } }
    }

    /// + › a new terminal, browser tab or agent chat, opened on screen as it starts (an agent chat with an
    /// empty message box). False when this Mac cannot open one now.
    public func openNewTab(_ kind: NewTab) async -> Bool {
        guard let option = newTabOptions.first(where: { $0.id == kind.rawValue }) else { return false }
        closeCovers()
        gridRequest = false
        _ = await createTab(option)
        return true
    }

    public enum Panel: Sendable {
        case changes, session, subagents, checkpoints, events, replay, files, turns, display, status, copy
        case subagent(String)
        case find
    }

    /// The chat on screen: an agent tab's, or a terminal's on its chat face.
    private var chatOnScreen: (surface: AgentChatSurface, store: AgentChatStore)? {
        guard !gridShown, let workspace, let id = activeTabID, let tab = workspaceTab(id) else { return nil }
        if tab.kind == .agent { return (surface(id), chatStore(tab, workspace)) }
        guard showsChatFace(tab, in: workspace), let chat = terminalChatSessionID(tab, in: workspace) else { return nil }
        return (surface(id), terminalChatStore(tab, in: workspace, chatSession: chat, faces: pairFaces(tab, in: workspace)))
    }

    public var showsChat: Bool { chatOnScreen != nil }

    /// Opens a panel of the chat on screen. False when there is no chat, or the chat has nothing to show there.
    public func show(_ panel: Panel) -> Bool {
        guard let (surface, store) = chatOnScreen else { return false }
        closeCovers()
        surface.closeCovers()
        switch panel {
        case .changes:
            guard AgentChatSurface.hasAgentEdits(store) else { return false }
            surface.openAllChanges(of: store)
        case .session: surface.parityRoute = .sessionInfo
        case .subagents: surface.parityRoute = .subagents
        case .checkpoints:
            guard store.source.supportsCheckpoints else { return false }
            surface.parityRoute = .checkpoints
        case .events: surface.parityRoute = .eventInspector
        case .replay: surface.parityRoute = .replay
        case .files: surface.showArtifacts = true
        case .turns:
            guard !store.turns.isEmpty else { return false }
            surface.openTurnNavigator()
        case .status: surface.openStatus()
        case .copy: surface.showCopyChoices = true
        case .subagent(let id): surface.parityRoute = .subagent(id)
        case .display: surface.showDisplaySettings = true
        case .find:
            guard !store.turns.isEmpty else { return false }
            surface.openFind()
        }
        return true
    }

    /// The subagents of the chat on screen.
    public var subagentsOnScreen: [AgentSubagent] { chatOnScreen?.store.subagents ?? [] }

    /// Scrolls the chat on screen to `words`. False when there is no chat, or it does not have them.
    public func find(_ words: String) async -> Bool {
        guard let (surface, store) = chatOnScreen else { return false }
        closeCovers()
        surface.closeCovers()
        return await surface.openFind(words, in: store)
    }

    /// The chat's next or previous found match. False when nothing was found.
    public func stepMatch(forward: Bool) -> Bool {
        guard let find = chatOnScreen?.surface.find, !find.matches.isEmpty else { return false }
        if forward { find.next() } else { find.previous() }
        return true
    }

    /// The chat's next or previous turn. False when there is no chat, or it is empty.
    public func stepTurn(forward: Bool) -> Bool {
        guard let (surface, store) = chatOnScreen, !store.turns.isEmpty else { return false }
        surface.stepTurn(forward: forward, store: store)
        return true
    }

    /// The Mac's own list of agent chats, to search. False when this Mac has none to list.
    public func openAgentChats() -> Bool {
        guard canListAgentChats else { return false }
        closeCovers()
        showsAgentChats = true
        return true
    }

    /// Find in the page on screen. False when it is not a page from the Mac.
    public func findInPage() -> Bool {
        guard !gridShown, let id = activeTabID, let tab = workspaceTab(id), tab.kind == .browser,
              let page = browser(tab) as? StreamedBrowserModel else { return false }
        page.showFind()
        return true
    }

    /// Scrolls the chat on screen to its first or newest message. False when there is no chat.
    public func scrollChat(toTop: Bool) -> Bool {
        guard let (surface, _) = chatOnScreen else { return false }
        if toTop { surface.scrollToTop() } else { surface.scrollToBottom() }
        return true
    }

    /// Shows the chat or the terminal of the tab on screen. False when it has no such face.
    public func show(chatFace: Bool) -> Bool {
        guard let workspace, let id = activeTabID, let tab = workspaceTab(id) else { return false }
        if tab.kind == (chatFace ? .agent : .terminal), !showsChatFace(tab, in: workspace) { return true }
        let faces = pairFaces(tab, in: workspace)
        guard faces.offered, chatFace ? faces.chatEnabled : faces.terminalEnabled else { return false }
        gridRequest = false
        swapTerminalChat(id, to: chatFace ? .chat : .terminal)
        return true
    }

    /// The browser tab on screen goes a page back or forward. False when it cannot.
    public func turnPage(forward: Bool) -> Bool {
        guard !gridShown, let id = activeTabID, let tab = workspaceTab(id), tab.kind == .browser else { return false }
        let page = browser(tab)
        guard forward ? page.canGoForward : page.canGoBack else { return false }
        if forward { page.goForward() } else { page.goBack() }
        return true
    }
}
#endif
