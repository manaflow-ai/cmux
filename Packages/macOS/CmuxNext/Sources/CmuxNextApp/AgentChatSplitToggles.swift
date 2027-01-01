import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextFloating

/// The chat header's Terminal and Browser splits, its Changes diff and its Preview page (acpmux
/// header/quickActions.ts), each the panel its button owns, as in Claude Code desktop's top right (cx-00n1). Toggling (`mode:
/// "toggle"`, as in T3 Chat and ChatGPT): the first click opens its split, the second closes it, and a click after
/// the user closed it opens a new one; Terminal adds one per click (``AgentChatTerminalAdds``, on by default). Every
/// button opens on the chat's right by ``RightColumnPlacement``, never in a third column: Terminal
/// and Browser as a tab in the pane already holding that kind, else a split below the right pane
/// (Leo, 2026-10-31: "you only need the rightmost botom auto split when there's a terminal that gets
/// opened when there's already a browser, and vice versa").
///
/// One history per chat tab. Each opening keeps its own creation result (ChatSplitOpening).
@MainActor
final class AgentChatSplitToggles {
    static let changes = "openDiffViewer"
    static let files = "files"
    static let preview = AgentPaneModel.previewAction

    /// A creation must also be the right kind of panel for the button.
    private static let panels: [String: @MainActor (TabModel) -> Bool] = [
        changes: { $0.page == "diff" },
        files: { $0.page == InternalPageID.files.rawValue },
        preview: { $0.kind == .browser },
        "splitBrowserRight": { $0.kind == .browser },
        "splitDown": { $0.kind == .pty || $0.kind == .remoteTerminal },
        "splitRight": { $0.kind == .pty || $0.kind == .remoteTerminal },
    ]
    private static let buttons = panels.keys.sorted()

    private let requests: ChatSplitRequests
    init(requests: ChatSplitRequests = ChatSplitRequests()) { self.requests = requests }

    private var opened: [ChatSplitOpening] = []

    /// Toggles header action `id` on chat tab `chat` (in `store`): closes the split it opened while it is in the chat's
    /// workspace, else opens one (an untracked kind just runs; Terminal always opens one with `terminalButtonAdds` on).
    /// `extra`: more arguments for the action (Changes' chat turn or patch, ``AgentPaneDiffTurn/actionArguments``).
    func toggle(_ id: String, cwd: String?, url: String? = nil, extra: [String: ActionValue] = [:], chat: String, store: DaemonStore?,
                actions: AgentChatTabActions) {
        open(id, cwd: cwd, url: url, extra: extra, chat: chat, store: store, actions: actions,
             toggling: !AgentChatTerminalAdds().adds(id))
    }

    /// Open another split, or close this button's own split on a toggle click.
    func open(_ id: String, cwd: String?, url: String? = nil, extra: [String: ActionValue] = [:], chat: String, store: DaemonStore?,
              actions: AgentChatTabActions, toggling: Bool = false) {
        guard let matches = Self.panels[id], let store, let tabs = store.tabs(inWorkspaceHolding: chat) else {
            return Self.run(id, cwd: cwd, url: url, extra: extra, chat: chat, store: store, actions: actions)
        }
        if toggling, let index = opened.lastIndex(where: { $0.id == id }),
           let split = opened.remove(at: index).tab(in: tabs, chat: chat, store: store) {
            return actions.close(tab: split.id)
        }
        // Preview opens the chat's page; a click with none (its page closed elsewhere) opens nothing.
        if id == Self.preview, url == nil { return }
        // Split Down splits the chat itself. Every other button starts from the chat, so
        // RightColumnPlacement keeps one right-side pane and puts later opens in it or below it, even
        // when the user opened or moved the earlier pane.
        // Open mode adds one per click: keep the recent ones, enough to identify each button's tab.
        opened = AgentChatTerminalAdds().room(in: opened, limit: 8) { $0.id }
        let opening = ChatSplitOpening(id: AgentChatTerminalAdds().logged(id), chat: chat, store: store, tabs: tabs, matches: matches)
        opened.append(opening)
        opening.run(in: requests) { Self.run(id, cwd: cwd, url: url, extra: extra, chat: chat, store: store, actions: actions) }
    }

    /// Runs header action `id` on the chat. Changes and Preview run through the shared
    /// AgentBesidePlacement right-column rule, Terminal and Browser through LinkOpener's
    /// (``AgentChatTabActions/openTool``): each measures every pane on the chat's right, including
    /// panes the user opened or moved independently.
    private static func run(_ id: String, cwd: String?, url: String?, extra: [String: ActionValue] = [:], chat: String,
                            store: DaemonStore?, actions: AgentChatTabActions) {
        switch id {
        case changes:
            // The chat's repository, whichever tab the diff opens beside; with the chat's turn for Last turn.
            let path = cwd ?? store?.tab(id: chat)?.cwd
            actions.runBeside(id, arguments: (path.map { ["path": .string($0)] } ?? [:]).merging(extra) { first, _ in first }, on: nil)
        case files:
            actions.openFiles(cwd ?? store?.tab(id: chat)?.cwd, on: nil)
        case preview:
            guard let url else { return }
            actions.runBeside("openBrowser", arguments: ["url": .string(url)], on: nil)
        default:
            actions.run(id, cwd: cwd)
        }
    }

    /// The chat header's state (cx-00n1): the tab's pin, whether the panes beside the chat show,
    /// and the splits whose button is lit, the ones a toggle click would close (each button's last
    /// split, while it is in the chat's workspace). One read, so ``AgentChatHeaderWatch`` observes
    /// exactly what the page shows. `pullRequest` names the chat folder's pull request (cx-tcwj): nil
    /// for a chat whose folder is not on this Mac.
    func headerState(chat: String, store: DaemonStore?, pullRequest: AgentChatPullRequest? = nil) -> AgentPaneHeaderState {
        guard let store else { return AgentPaneHeaderState() }
        let tabs = store.tabs(inWorkspaceHolding: chat) ?? []
        let lit = AgentChatTerminalAdds().lit(Self.buttons.filter { id in
            opened.last(where: { $0.id == id })?.tab(in: tabs, chat: chat, store: store) != nil
        })
        var state = AgentPaneHeaderState(pinned: store.tab(id: chat)?.pinned ?? false,
                                         sideTabs: Self.sideTabs(of: chat, in: store) == .shown, lit: lit,
                                         floatingChat: QuickComposerTunables.floatingChat.value)
        state.pullRequest = pullRequest?.badge(cwd: store.tab(id: chat)?.cwd); state.workspace = store.workspace(holdingTab: chat).map { AgentPaneHeaderWorkspace($0) } // the glass toolbar title
        return state
    }

    /// [+] New tab, which becomes Hide tabs in the same spot (cx-qom0, ChatGPT's right column). On a
    /// chat alone, `openColumn` opens a New Tab page right of it. With panes beside the chat, the
    /// click hides them by zooming the chat, which closes nothing; on a zoomed chat it shows them
    /// again. Returns whether the panes beside the chat show after the click; nil when the store
    /// does not list the chat.
    /// `openColumn` returns whether it started the page; until the page's split shows (the page is
    /// made, then moved), a second click opens no second page.
    func sideTabs(chat: String, store: DaemonStore?, actions: AgentChatTabActions, openColumn: () -> Bool,
                  now: ContinuousClock.Instant = .now) -> Bool? {
        guard let store, let state = Self.sideTabs(of: chat, in: store) else { return nil }
        switch state {
        case .alone:
            if let opening, now - opening < Self.openingWait { return true }
            guard openColumn() else { return false }
            opening = now
            return true
        case .shown, .hidden:
            opening = nil
            actions.run("toggleSplitZoom", cwd: nil)
            return state == .hidden
        }
    }

    /// When [+] last started a New Tab page column.
    private var opening: ContinuousClock.Instant?
    /// How long a started column may take to show before a click opens another.
    private static let openingWait: Duration = .seconds(3)

    enum SideTabs { case alone, shown, hidden }

    /// Whether chat tab `chat` is alone on its screen, has panes showing beside it, or hides them
    /// (its pane zoomed).
    static func sideTabs(of chat: String, in store: DaemonStore) -> SideTabs? {
        guard let pane = store.tab(id: chat).flatMap({ store.pane(containing: $0.surface) }),
              let screen = store.workspace(containing: pane.handle)?.screens.first(where: { $0.panes.contains { $0 === pane } })
        else { return nil }
        if screen.zoomedPane == pane.handle { return .hidden }
        return screen.panes.count > 1 ? .shown : .alone
    }
}
