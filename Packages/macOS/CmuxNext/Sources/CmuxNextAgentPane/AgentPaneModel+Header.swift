import AppKit
public import CmuxNextActions
import CmuxNextDesign
import CmuxNextWakeups
import Foundation

/// A destination the chat can move to. The page only receives targets the host can route through
/// the existing CloudMove action; the id is validated again when the page asks to move.
public struct AgentPaneMoveTarget: Equatable, Sendable {
    /// ``localID`` names this Mac (Bring Back Local); any other id is a Cloud machine's.
    public static let localID = "local"
    public let id: String
    public let label: String
    public let status: String
    /// `local` (this Mac) or `cloud`: the icon the page's Move to… row shows.
    public let kind: String
    /// Why a move there would refuse now: the row is greyed with it.
    public let reason: String?

    public init(id: String, label: String, status: String = "", kind: String = "cloud", reason: String? = nil) {
        self.id = id
        self.label = label
        self.status = status
        self.kind = kind
        self.reason = reason
    }

    /// Whether a title-menu move for `requested` may run on a tab now showing `shown`: only the
    /// chat whose menu was opened moves; a tab with no chat or another chat moves nothing.
    public nonisolated static func tabStillShows(_ shown: String?, requested: String) -> Bool {
        guard let shown, !requested.isEmpty else { return false }
        return shown == requested
    }

    /// Move to… filters out legacy Cloud v1 machine rows; SSH machines stay.
    public nonisolated static func withoutV1Machines(_ targets: [AgentPaneMoveTarget]) -> [AgentPaneMoveTarget] {
        targets.filter { $0.kind != "cloud" }
    }

    /// Whether the title menu may list Cloud move targets: signed in, with the machine list loaded
    /// for the account signed in now (the App's `CloudService.hasLoadedCurrentMachines`).
    public nonisolated static func offered(signedIn: Bool, loadedCurrent: Bool) -> Bool {
        signedIn && loadedCurrent
    }

    var reply: [String: Any] {
        var value: [String: Any] = ["id": id, "label": label, "kind": kind]
        if !status.isEmpty { value["status"] = status }
        if let reason { value["reason"] = reason }
        return value
    }
}

/// The app side of the chat header (`pane.action`, `pane.tabState`): runs a
/// ``AgentPaneModel/headerActions`` id on the chat's tab, a split in `cwd` when given,
/// toggles a quick action's split (`mode: "toggle"`: close the one it opened, else open),
/// and reads the header's state (``AgentPaneHeaderState``: the pin the "..." menu's labels show,
/// whether the panes beside the chat show, and which toggles are lit).
public struct AgentPaneHeaderHooks {
    public var run: @MainActor (String, String?) -> Void
    public var toggle: @MainActor (String, String?) -> Void
    public var tabState: @MainActor () -> AgentPaneHeaderState
    /// Opens side session `fork` of chat session `chat` beside the chat's tab (New side chat, a
    /// `/btw` side session): a tab in the chat's side pane when one is open, else a new split
    /// (``AgentSidePanes``).
    public var openSide: @MainActor (_ chat: String, _ fork: String) -> Void
    /// Opens acpmux session `id` on the chat's right as a link opens (`layout.linkPlacement`): a
    /// tab in the pane on its right, else a new split there; false when nothing opened.
    public var openRight: @MainActor (String) -> Bool
    /// Opens acpmux session `id` (a fork, a started Continue In…) at a ``AgentForkDestination``: a
    /// new tab beside the chat's, a split beside it, a new workspace or a new window, so the chat
    /// keeps its own tab and session; false when nothing opened.
    public var openTab: @MainActor (String, AgentForkDestination) -> Bool
    /// Shows subagent `agent` of session `session` in an agent pane right of the chat
    /// (``AgentSubagentPanes``), focused with `focus`; false when no pane opened.
    public var openSubagent: @MainActor (_ session: String, _ agent: String, _ focus: Bool) -> Bool
    /// This chat's tab follows its shown subagent. An identity update without a loaded title keeps
    /// the name bound at open; returning to the chat clears both name and tone.
    /// `mark`: the harness whose mark the subagent's row draws, nil for the subagent mark.
    public var showsSubagent: @MainActor (_ title: String?, _ tone: Int?, _ keepingTitle: Bool, _ mark: String?) -> Void
    /// A subagent pane goes back to the chat that opened it: that chat's tab takes focus and this tab
    /// closes; false when no opening chat tab is open (the page then shows the chat in place).
    public var backToChat: @MainActor () -> Bool
    /// The subagent this pane shows is in state `facts` (nil: it shows its chat again), for its tab's
    /// hover card and spinner (``SubagentTabTitles/showFacts(_:inTab:)``).
    public var showsSubagentFacts: @MainActor (_ facts: SubagentTabFacts?) -> Void
    /// Opens `viewer` (a background process's read-only terminal) in a tab beside the chat; false
    /// when no tab opened.
    public var openProcess: @MainActor (_ viewer: AgentPaneProcessViewer) -> Bool
    /// A started chat's New Chat Here: a New Tab page in folder `cwd`, in a tab beside the chat's;
    /// false when none opened.
    public var newChat: @MainActor (String) -> Bool
    /// [+] New tab / Hide tabs: opens, hides or shows the panes beside the chat; whether they show
    /// after it, nil when it could not run.
    public var sideTabs: @MainActor () -> Bool?
    /// Preview: toggles (`true`) or opens a browser tab beside the chat on a local page.
    public var preview: @MainActor (String?, Bool) -> Void
    /// The right-click menu's quick actions, saved to `agent-pane/layout.json`; whether they were.
    public var saveQuickActions: @MainActor ([AgentPaneQuickAction]) async -> Bool
    /// The "..." menu's Move to Floating Chat (cx-b9qi): Start Agent's panel holds session `id` and
    /// the tab closes; false when it could not (the floating chat is off).
    public var moveToFloatingChat: (@MainActor (String) -> Bool)?
    /// Asks for the chat folder's pull request again (`pane.tabState {refresh: true}` at a turn's
    /// end, cx-ncc.77.1); the answer is pushed with the header state.
    public var refreshPullRequest: (@MainActor () -> Void)?
    /// Shows and focuses the tab that shows acpmux session `id` already, so a chat never streams in
    /// two tabs (``AgentPaneOfferOpen``); false when no tab shows it.
    public var showSession: @MainActor (String) -> Bool
    /// Shows and focuses a tab that shows acpmux session `id` in any workspace or window, switching
    /// to it (Needs you's Jump to workspace, ``AgentPaneAskOpen``); false when no tab shows it.
    public var jumpToSession: @MainActor (String) -> Bool
    /// Hands `reveal` (a ``AgentPaneView/revealTurn(_:)`` value) to the page of the tab that shows
    /// acpmux session `id` already, the one ``showSession`` (else ``jumpToSession``) shows; false
    /// when no tab shows it. Needs you's another chat's ask (``AgentPaneAskOpen``). Nil: none.
    public var revealInSession: (@MainActor (_ session: String, _ reveal: String) -> Bool)?
    /// ``openRight`` whose new tab's page gets `reveal` with its handshake (``revealInSession``).
    /// Nil: no open takes a reveal.
    public var openRightRevealing: (@MainActor (_ session: String, _ reveal: String) -> Bool)?
    /// Whether a tab in any workspace or window shows acpmux session `id` already, the one
    /// ``jumpToSession`` would switch to: the right-click's Go to Chat shows only then
    /// (``AgentPaneOfferOpen/goTo(_:sender:in:)``). None by default.
    public var hasTab: @MainActor (String) -> Bool
    /// Whether acpmux session `session` is of chat `chat`'s family: a sub-session it started at any
    /// depth, or the session that started it (acpmux `startedBy`, mirrored by the app's turn-state
    /// watch). ``AgentPaneOfferOpen`` opens only those, or the pane's own sessions; none by default.
    public var isFamily: @MainActor (_ session: String, _ chat: String) -> Bool
    /// Changes with more `openDiffViewer` arguments, toggled (`true`) or opened: a chat turn
    /// (``AgentPaneDiffTurn``), the diff beside the chat with that turn as its Last turn, or the
    /// turn's own patch (``AgentPaneDiffPatch``), a diff tab that shows only that patch. Nil: the
    /// header runs Changes without a turn, and the page shows a patch's changes itself.
    public var diffOpen: (@MainActor (_ cwd: String?, _ arguments: [String: ActionValue], _ toggle: Bool) -> Void)?
    /// The header's state as the page last read or was pushed it, read without starting a watch:
    /// the palette's switches for the header toggles (``AgentPageCommand/isOn(in:)``). Nil: unknown.
    public var shown: (@MainActor () -> AgentPaneHeaderState)?
    /// Eligible Cloud machines for the title menu's Move to machine submenu.
    public var moveTargets: @MainActor () -> [AgentPaneMoveTarget]
    /// Dispatches an existing CloudMove operation to one validated target machine, for the chat
    /// `session` names; false (nothing moved) when the tab no longer shows that chat.
    public var moveToMachine: @MainActor (_ machine: String, _ session: String) -> Bool
    /// Whether the chat's tab still shows acpmux session `session` (a session-bound `action.run`).
    public var showsChat: @MainActor (String) -> Bool
    /// Whether the chat is half of a terminal and chat pair, so its "..." offers Switch to Terminal
    /// (`pane.tabState {terminalSwitch: true}`'s `terminalSwitch`, read as the menu opens). None by default.
    public var switchesToTerminal: @MainActor () -> Bool
    /// Whether a terminal of this app runs the chat's conversation now (`pane.tabState {terminalSwitch: true}`'s
    /// `terminalRuns`): the chat that follows it takes over through the app, which ends that terminal's agent
    /// (webviews direct.ts `takeOver`). None by default.
    public var runsInTerminal: @MainActor () -> Bool = { false }

    public init(run: @escaping @MainActor (String, String?) -> Void,
                toggle: (@MainActor (String, String?) -> Void)? = nil,
                tabState: @escaping @MainActor () -> AgentPaneHeaderState,
                openSide: @escaping @MainActor (String, String) -> Void = { _, _ in },
                openRight: @escaping @MainActor (String) -> Bool = { _ in false },
                openTab: @escaping @MainActor (String, AgentForkDestination) -> Bool = { _, _ in false },
                openSubagent: @escaping @MainActor (String, String, Bool) -> Bool = { _, _, _ in false },
                showsSubagent: @escaping @MainActor (String?, Int?, Bool, String?) -> Void = { _, _, _, _ in },
                backToChat: @escaping @MainActor () -> Bool = { false },
                showsSubagentFacts: @escaping @MainActor (SubagentTabFacts?) -> Void = { _ in },
                openProcess: @escaping @MainActor (AgentPaneProcessViewer) -> Bool = { _ in false },
                newChat: @escaping @MainActor (String) -> Bool = { _ in false },
                sideTabs: @escaping @MainActor () -> Bool? = { nil },
                preview: @escaping @MainActor (String?, Bool) -> Void = { _, _ in },
                saveQuickActions: (@MainActor ([AgentPaneQuickAction]) async -> Bool)? = nil,
                moveToFloatingChat: (@MainActor (String) -> Bool)? = nil,
                refreshPullRequest: (@MainActor () -> Void)? = nil,
                showSession: @escaping @MainActor (String) -> Bool = { _ in false },
                jumpToSession: @escaping @MainActor (String) -> Bool = { _ in false },
                hasTab: @escaping @MainActor (String) -> Bool = { _ in false },
                isFamily: @escaping @MainActor (_ session: String, _ chat: String) -> Bool = { _, _ in false },
                moveTargets: @escaping @MainActor () -> [AgentPaneMoveTarget] = { [] },
                moveToMachine: @escaping @MainActor (_ machine: String, _ session: String) -> Bool = { _, _ in false },
                showsChat: @escaping @MainActor (String) -> Bool = { _ in false },
                switchesToTerminal: @escaping @MainActor () -> Bool = { false }) {
        self.run = run
        self.toggle = toggle ?? run
        self.tabState = tabState
        self.openSide = openSide
        self.openRight = openRight
        self.openTab = openTab
        self.openSubagent = openSubagent
        self.showsSubagent = showsSubagent
        self.backToChat = backToChat
        self.showsSubagentFacts = showsSubagentFacts
        self.openProcess = openProcess
        self.newChat = newChat
        self.sideTabs = sideTabs
        self.preview = preview
        self.saveQuickActions = saveQuickActions ?? { _ in false }
        self.moveToFloatingChat = moveToFloatingChat
        self.refreshPullRequest = refreshPullRequest
        self.showSession = showSession
        self.jumpToSession = jumpToSession
        self.hasTab = hasTab
        self.isFamily = isFamily
        self.moveTargets = moveTargets
        self.moveToMachine = moveToMachine
        self.showsChat = showsChat
        self.switchesToTerminal = switchesToTerminal
    }

    /// The header's state (`pane.tabState`); `refresh` first asks for the pull request again.
    @MainActor func state(refresh: Bool) -> AgentPaneHeaderState {
        if refresh { refreshPullRequest?() }
        return tabState()
    }

    /// The "..." menu's Move to Floating Chat (`pane.action {id: "floatingChat"}`).
    static let floatingChatAction = "floatingChat"

    /// The header's `pane.action` ids that are not app actions on its tab, for chat `session` (nil:
    /// the New Tab page): Move to Floating Chat. Nil for any other id.
    @MainActor func respond(toOther id: String, session: String?) -> [String: Any]? {
        guard id == Self.floatingChatAction else { return nil }
        guard let session, let moveToFloatingChat, moveToFloatingChat(session) else {
            return AgentPaneReply.failure(code: "unavailable", message: "The floating chat is off")
        }
        return AgentPaneReply.success()
    }
}

extension AgentPaneModel {
    /// The app actions the chat header runs on its tab (`pane.action`): the Terminal, Split Down and
    /// Browser splits, Changes' diff, Files' tree (not an app action) and the "..." menu's tab verbs. Preview has its own request.
    public static let headerActions: Set<String> = [
        "splitRight", "splitDown", "splitBrowserRight", "openDiffViewer", "files", "renameTab", "palette.toggleTabPin",
        "moveSurfaceToPaneRight", "palette.moveTabToNewWorkspace", "tab.moveToNewWindow", "closeTab",
    ]

    /// The header's Changes, the diff viewer beside the chat.
    static let diffAction = "openDiffViewer"
    /// The header's [+] New tab / Hide tabs (`pane.action {id: "sideTabs"}`), answered with `{shown}`.
    static let sideTabsAction = "sideTabs"
    /// The header's Preview (`pane.action {id: "preview", url}`), ``AgentPaneRequest/preview(url:toggle:)``.
    public static let previewAction = "preview"
    /// The header's Files (`pane.action {id: "files"}`), a tree of the chat's folder beside it.
    public static let filesAction = "files"

    /// `pane.action` runs a listed action on a chat (never the New Tab page); `pane.tabState`
    /// reads the header's state. Archive and Mark as Unread are the page's own acpmux requests
    /// (`_acpmux/archive`, `_acpmux/markUnread`, cx-jlzsf); Archive then closes the tab with `pane.action`.
    func respondToHeader(_ request: AgentPaneRequest) async -> [String: Any] {
        switch request {
        case .paneAction(Self.sideTabsAction, _, _):
            guard newTab == nil, let shown = header?.sideTabs() else {
                return AgentPaneReply.failure(code: "unsupported", message: "Unsupported agent pane request: pane.action sideTabs")
            }
            return AgentPaneReply.success(["shown": shown])
        case .preview(let url, let toggle):
            guard newTab == nil, let header else {
                return AgentPaneReply.failure(code: "unsupported", message: "Unsupported agent pane request: pane.action preview")
            }
            if let url {
                guard !chatIsElsewhere, URL(string: url)?.isAgentPanePreview == true else {
                    return AgentPaneReply.failure(code: "open_failed", message: Self.openPreviewFailedMessage)
                }
                guard transport.gestures.consume() else { return Self.transportFailure(.gestureRequired) }
            }
            header.preview(url, toggle)
            return AgentPaneReply.success()
        case .setQuickActions(let list):
            guard newTab == nil, let header, await header.saveQuickActions(list) else {
                return AgentPaneReply.failure(code: "unsupported", message: "Unsupported agent pane request: pane.setQuickActions")
            }
            return AgentPaneReply.success()
        case .paneAction(let id, let cwd, let toggle):
            guard newTab == nil, Self.headerActions.contains(id), let header else {
                return header?.respond(toOther: id, session: newTab == nil ? sessionId : nil) ?? AgentPaneReply.failure(code: "unsupported", message: "Unsupported agent pane request: pane.action")
            }
            // The Terminal split names the chat's folder; agent-home is the chat's only.
            let folder = folderForOtherTabs(cwd)
            if toggle { header.toggle(id, folder) } else { header.run(id, folder) }
            // `ran`: the page knows the App took the action (a host without panes, such as the
            // gallery, answers null), so its diff link opens the diff beside the chat, not in place.
            return AgentPaneReply.success(["ran": true])
        case .moveToMachine(let machineID, let session):
            guard newTab == nil, let header,
                  header.moveTargets().contains(where: { $0.id == machineID }),
                  transport.gestures.consume(),
                  header.moveToMachine(machineID, session) else {
                return AgentPaneReply.failure(code: "unavailable", message: "This chat cannot move to that machine.")
            }
            return AgentPaneReply.success(["ran": true])
        case .diffTurn(let turn, let cwd, let toggle):
            guard newTab == nil, let header else {
                return AgentPaneReply.failure(code: "unsupported", message: "Unsupported agent pane request: pane.action")
            }
            let folder = folderForOtherTabs(cwd)
            if let diffOpen = header.diffOpen { diffOpen(folder, turn.actionArguments, toggle) }
            else if toggle { header.toggle(Self.diffAction, folder) } else { header.run(Self.diffAction, folder) }
            return AgentPaneReply.success(["ran": true])
        case .diffPatch(let patch, let cwd, let toggle):
            // No hook (a host without diff tabs): the page shows the turn's changes itself.
            guard newTab == nil, let diffOpen = header?.diffOpen else {
                return AgentPaneReply.failure(code: "unsupported", message: "Unsupported agent pane request: pane.action")
            }
            diffOpen(folderForOtherTabs(cwd), patch.actionArguments, toggle)
            return AgentPaneReply.success(["ran": true])
        case .sessionInfo(let info):
            sessionInfo.update(info)
            return AgentPaneReply.success()
        case .sessionInfoOverlays(let rects):
            sessionInfo.updateOverlays(rects)
            return AgentPaneReply.success()
        case .sessionInfoPinch(let pinch):
            sessionInfo.updatePinch(pinch)
            return AgentPaneReply.success()
        case .toastAvoidance(let rect):
            setToastAvoidance(rect)
            return AgentPaneReply.success()
        case .toast(let message, let isError, let group, let always):
            guard let onToast else {
                return AgentPaneReply.failure(code: "unsupported", message: "Unsupported agent pane request: pane.toast")
            }
            let kind = "agentPane.\(group ?? "feedback")"
            onToast(CmuxToast(id: kind, message: message, tone: isError ? .error : .neutral, alwaysShown: always))
            return AgentPaneReply.success()
        case .hostGlass(let surfaces):
            // Drawn before the reply, which only confirms: the page shows a surface's content first and
            // reports its box once that content is on screen (hostGlass.ts, the hold).
            hostGlass.update(surfaces)
            return AgentPaneReply.success()
        case .copyText(let text):
            guard transport.gestures.consume() else {
                return Self.transportFailure(.gestureRequired)
            }
            guard writeClipboard(text) else {
                return AgentPaneReply.failure(code: "unavailable", message: "Could not copy text")
            }
            return AgentPaneReply.success()
        case .tabRowTools(let width, let need):
            tabRow.report(width: CGFloat(width), need: need.map { CGFloat($0) }) // used only while the pane offered the row
            return AgentPaneReply.success()
        case .tabRowToolsSet(let tools):
            guard tabRow.nativeToolsEnabled else { return AgentPaneReply.success() }
            setTabRowTools(tools)
            return AgentPaneReply.success()
        case .customizationsMenu(let x, let y):
            // Only a click of the person's opens it: a page cannot pop a menu on its own.
            guard transport.gestures.consume() else { return Self.transportFailure(.gestureRequired) }
            guard onCustomizationsMenuRequested?(CGPoint(x: x, y: y)) == true else {
                return AgentPaneReply.failure(code: "unavailable", message: "No customizations menu")
            }
            return AgentPaneReply.success()
        case .newTabToolbarMenu(let button, let x, let y, let width, let height):
            guard newTab != nil else { return Self.unsupported("newTab.toolbarMenu") }
            guard transport.gestures.consume() else { return Self.transportFailure(.gestureRequired) }
            guard onNewTabToolbarMenuRect?(button, CGRect(x: x, y: y, width: width, height: height)) == true else {
                return AgentPaneReply.failure(code: "unavailable", message: "No toolbar menu")
            }
            return AgentPaneReply.success()
        case .tabRowToolsPopupClosed(let id, let reason):
            tabRowPopups.closed?(id, reason)
            return AgentPaneReply.success()
        case .tabRowToolsOpenMenu(let id, let menuItemID):
            guard tabRow.nativeToolsEnabled else { return AgentPaneReply.success() }
            onTabRowToolMenuRequested?(id, menuItemID)
            return AgentPaneReply.success()
        case .tabState(let refresh, let terminalSwitch):
            guard let header else {
                return AgentPaneReply.failure(code: "unsupported", message: "Unsupported agent pane request: pane.tabState")
            }
            var state = header.state(refresh: refresh).reply
            let moves = offeredMoves()
            state["moves"] = moves.ids
            state["moveReasons"] = moves.reasons
            state["moveTargets"] = header.moveTargets().map(\.reply)
            if terminalSwitch { (state["terminalSwitch"], state["terminalRuns"]) = (header.switchesToTerminal(), header.runsInTerminal()) }
            return AgentPaneReply.success(state)
        case .sideChat(let fork, let splitRight):
            return await AgentPaneSideChat.open(fork, splitRight: splitRight, in: self)
        case .subagentPane(let agent, let focus, let title, let tone, let mark):
            // The chat's own subagent, in a pane of its own; not from a New Tab page. A refusal
            // answers `opened: false`, and the page shows the subagent in this pane instead.
            guard let sessionId, newTab == nil, let header else {
                return AgentPaneReply.failure(code: "unsupported", message: "Unsupported agent pane request: chat.subagentPane")
            }
            // Its tab is named after the subagent, not the chat (SubagentTabTitles).
            SubagentTabTitles.shared.name(agent, of: sessionId, title: title, tone: tone, mark: mark)
            return AgentPaneReply.success(["opened": header.openSubagent(sessionId, agent, focus)])
        case .subagentShown(let agent, let title, let tone, let facts, let mark):
            // A subagent pane's own page: its tab's name follows what it shows. Not from a New Tab page.
            guard newTab == nil else {
                return AgentPaneReply.failure(code: "unsupported", message: "Unsupported agent pane request: chat.subagentShown")
            }
            // A page built again opens on what this one shows (``shownSubagent``), or on the chat.
            shownSubagent = agent.flatMap { AgentPaneShownSubagent(subagent: $0, session: sessionId) }
            guard let header else {
                return AgentPaneReply.failure(code: "unsupported", message: "Unsupported agent pane request: chat.subagentShown")
            }
            // Preserve the parent chat's collision-avoided tone when recorded, so a fresh subagent page
            // cannot recolor the tab to an uncoordinated hash tone.
            let resolvedTone: Int? = agent.flatMap { id in
                tone.flatMap { received in
                    sessionId.flatMap { SubagentTabTitles.shared.tone(of: id, of: $0) } ?? received
                }
            }
            header.showsSubagent(agent == nil ? nil : title, resolvedTone, agent != nil && title == nil, agent == nil ? nil : mark)
            // Its hover card and spinner say the subagent's own state, not its chat's.
            header.showsSubagentFacts(agent == nil ? nil : facts)
            return AgentPaneReply.success()
        case .subagentBack:
            // A subagent pane's own page: back to the chat tab that opened it. Not from a New Tab page.
            guard newTab == nil, let header else {
                return AgentPaneReply.failure(code: "unsupported", message: "Unsupported agent pane request: chat.subagentBack")
            }
            return AgentPaneReply.success(["back": header.backToChat()])
        case .processTerminal(let call):
            return AgentPaneProcessViewer.open(call, in: self)
        case .chatTab(let chat, let destination):
            // Only a chat this pane made (its fork's or handoff start's reply put it in the pane's
            // scope), never the chat itself, and not from a New Tab page. A refusal (another
            // machine's pane, no daemon) answers so: the page then opens the chat in this tab.
            #if DEBUG || CMUX_BENCH_HOOKS
            ChatOpenTrace.shared.mark(.forkOpenAsked)
            #endif
            guard let sessionId, newTab == nil, chat != sessionId, AgentPaneSideChat.holds(chat, chat: sessionId, in: self), let header,
                  header.openTab(chat, destination) else {
                return AgentPaneReply.failure(code: "unsupported", message: "Unsupported agent pane request: chat.openTab")
            }
            return AgentPaneReply.success()
        case .offerOpen(let session, let sender):
            return AgentPaneOfferOpen.respond(session, sender: sender, in: self)
        case .asksOpen(let session, let place, let there):
            return AgentPaneAskOpen.respond(session, at: place, there: there, in: self)
        case .asksAnswer(let ask):
            return await ask.respond(in: self)
        case .newChatHere(let cwd):
            guard sessionId != nil, newTab == nil, let header, header.newChat(cwd) else {
                return AgentPaneReply.failure(code: "unsupported", message: "Unsupported agent pane request: chat.newHere")
            }
            return AgentPaneReply.success()
        default:
            return AgentPaneReply.failure(code: "unsupported", message: "Unsupported agent pane request")
        }
    }
}

/// New side chat's view part: opens `fork` in the chat's one side pane, tagged its side chat by
/// acpmux (`_acpmux/side` or `_acpmux/btw`, cx-jlzsf). `fork` must be a session this pane made (its
/// reply put it in the pane's scope), or, for a chat on another machine, one that chat started there
/// (its daemon listed it, ``RemoteAgentSessionLinks``); never the chat itself. Kept off
/// ``AgentPaneModel``, whose type is at its size limit.
enum AgentPaneSideChat {
    /// True when the pane of chat `chat` may open `session` beside it.
    static func holds(_ session: String, chat: String, in model: AgentPaneModel) -> Bool {
        if model.transport.sessions.contains(session) { return true }
        // A route with no host (an older or test route) noted its daemon's links in the hostless map,
        // which a nil host reads.
        guard model.remoteChat else { return false }
        return RemoteAgentSessionLinks.shared.descends(session, from: chat, host: model.transport.remoteHostID)
    }

    /// `splitRight`: `/side`'s side chat opens in a new split right of the chat, half its width,
    /// whatever is on the right already: the chat's ``AgentSidePanes`` tracker marks it so, and the
    /// app's open reads the mark (#38042: "/side just opens a side chat (forked) as a right split").
    static func open(_ fork: String, splitRight: Bool = false, in model: AgentPaneModel) async -> [String: Any] {
        guard let sessionId = model.sessionId, model.newTab == nil, fork != sessionId, holds(fork, chat: sessionId, in: model),
              let header = model.header else {
            return AgentPaneReply.failure(code: "unsupported", message: "Unsupported agent pane request: chat.sideChat")
        }
        if splitRight { AgentSidePanes.chat(sessionId).splitRight(fork) }
        header.openSide(sessionId, fork)
        return AgentPaneReply.success()
    }
}

extension AgentPaneModel {
    /// The Cloud moves (`cloudMove`, `cloudBringBack`) the chat's right-click menu offers now, so the
    /// composer's picker offers the same: the App decides which apply (it hides Bring Back Local on a
    /// chat no move from this Mac put on its machine, and Move to Cloud on a chat of another machine).
    /// `reasons`: why each offered move would refuse now (a chat with no first message yet), as its menu row
    /// says under its title: the picker shows that row disabled with it, never a click that does nothing.
    func offeredMoves() -> (ids: [String], reasons: [String: String]) {
        func rows(_ items: [NSMenuItem]) -> [NSMenuItem] {
            items.flatMap { [$0] + rows($0.submenu?.items ?? []) }
        }
        let moves: Set<String> = ["cloudMove", "cloudBringBack"]
        var ids: [String] = [], reasons: [String: String] = [:]
        for item in rows((chatMoveItems ?? chatMenuItems)?() ?? []) {
            guard let id = ActionRegistry.menuRun(of: item)?.id.rawValue, moves.contains(id) else { continue }
            ids.append(id)
            // A row its target's reason disables (ActionTargetTitles.decorate set that reason as its help).
            if (item.target as? NSMenuItemValidation)?.validateMenuItem(item) == false, let reason = item.toolTip, !reason.isEmpty {
                reasons[id] = reason
            }
        }
        return (ids, reasons)
    }
}

extension AgentPaneModel {
    /// Keeps the page's bottom stack (`pane.toastAvoidance`); a change moves the window's toasts.
    func setToastAvoidance(_ box: AgentPaneSessionInfoOverlay?) {
        guard box != toastAvoidance else { return }
        toastAvoidance = box
        onToastAvoidance?()
    }
}
