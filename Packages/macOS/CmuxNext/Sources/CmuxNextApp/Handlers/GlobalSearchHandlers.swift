import CmuxHomeCore
import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextAgentLanes
import CmuxNextDaemon
import CmuxNextPalette
import CmuxNextWindowRules
import Foundation

/// Search All Windows (⌥⌘F): opens a palette page that searches as you type
/// across every tab on every machine, in all windows and in workspaces no
/// window shows: tab titles and places, terminal history and screens,
/// transcripts of Claude Code and Codex sessions in terminals on this Mac,
/// agent chats (open, closed, evicted and remote/peer acpmux sessions plus
/// indexed local harness chats), and Home/Chief conversations. An optional
/// `text` argument (the CLI's) is the starting query. Choosing a match shows
/// its tab (or opens the chat), runs Find for terminal text, and scrolls to
/// the matching message in agent chats.
enum GlobalSearchHandlers {
    static func bind(into registry: ActionRegistry, context ctx: AppActionContext) {
        registry.bind("globalSearch", invoke: { invocation in
            let query = invocation["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let tabs = searchable(ctx.services.machines.allWorkspaces,
                                  titles: TabTitleResolver(services: ctx.services),
                                  agentTabs: ctx.services.agentTabs)
            let hasChatSources = ctx.services.chatsFeed != nil || AgentLaneStore.shared.socketPath != nil
            guard !tabs.isEmpty || hasChatSources else { return ctx.refuse(GlobalSearchStrings.noTabs) }
            let chats = GlobalSearchChatWiring(
                windows: ctx.services.chatsFeed?.windows,
                socketPath: AgentLaneStore.shared.socketPath,
                localHostName: ctx.services.agentTabs.localHostName,
                searchHome: { [weak services = ctx.services] query in
                    guard let services else { return [] }
                    return await searchHome(query: query, services: services)
                },
                open: { [weak services = ctx.services] target in
                    if let services { openChatTarget(target, services: services) }
                }
            ).makeSource()
            let page = GlobalSearchPage.page(
                query: query, tabs: tabs, chats: chats,
                reveal: { located, needle in show(located, find: needle, revealTurn: nil, registry, ctx) },
                revealChat: { located, revealTurn in show(located, find: nil, revealTurn: revealTurn, registry, ctx) }
            )
            ctx.services.palette.show(page: page, relativeTo: ctx.activeWindow?.window)
        })
    }

    private static func searchHome(query: String, services: AppServices) async -> [GlobalSearchChatHit] {
        let store = services.home.homeStore
        return await GlobalSearchChatWiring.searchHome(
            query: query,
            loaded: {
                var names: [String: String] = [:], transcripts: [String: [GlobalSearchChatHit.HomeMessage]] = [:]
                for row in store.rows {
                    let name = services.home.chiefName(of: row.id) ?? row.title
                    if !name.isEmpty { names[row.id.rawValue] = name }
                    let items = store.transcript(for: row.id).filter { !$0.isRetracted }.map { GlobalSearchChatHit.HomeMessage(text: $0.plainText, createdAt: $0.createdAt) }
                    if !items.isEmpty { transcripts[row.id.rawValue] = items }
                }
                return (names, transcripts)
            },
            daemon: { ((try? await store.search($0, limit: 30)) ?? []).map { ($0.conversation.rawValue, $0.message.plainText, $0.message.createdAt) } }
        )
    }

    private static func openChatTarget(_ target: GlobalSearchChatHit.Target, services: AppServices) {
        guard ActionRunScope.viewChangeAllowed() else { return }
        switch target {
        case .agentChat(let key, let reveal): services.chatsOpener.open(key, reveal: reveal)
        case .agentSession(let sessionID, let host, let reveal):
            let tabs = services.agentTabs
            if let shown = tabs.tab(showing: sessionID, host: host) ?? tabs.tab(showing: sessionID), services.revealTab(shown) {
                if let reveal { tabs.revealTurn(reveal, in: shown) }
                return
            }
            let pane = services.windows.active?.focusedPane ?? services.windows.controllers.first?.focusedPane
            pane?.openAgentSession(sessionID) { key in if let reveal { tabs.revealTurn(reveal, in: key) } }
        case .homeConversation(let id):
            let cid = ConversationID(id)
            if services.home.dock.isClassic { services.home.pendingSelection = cid; AppActions.showHome(services) } else {
                AppActions.openDockRoute(AppActions.HomeDockRoute.conversation(id), services) { $0.openWhenListed(cid) }
            }
        }
    }

    /// Selects the match's tab in the window showing (or taking) its
    /// workspace, brings that window forward, and runs Find there for a
    /// terminal needle or scrolls to `revealTurn` for an agent chat tab.
    private static func show(_ located: LocatedTab, find needle: String?, revealTurn: String?,
                             _ registry: ActionRegistry, _ ctx: AppActionContext) {
        guard ActionRunScope.viewChangeAllowed(), let controller = ctx.window(showing: located.workspace.id) else { return }
        controller.state.selection.jump(to: located.tab.id, in: located.pane.id, byPerson: ActionRunScope.isPersonsAction())
        ctx.services.windows.bringToFront(controller)
        if let revealTurn, !revealTurn.isEmpty {
            ctx.services.agentTabs.revealTurn(revealTurn, in: located.tab.id, machine: ctx.services.daemon(for: located.pane).machineID)
        }
        guard let needle, !needle.isEmpty else { return }
        let find = { _ = registry.perform("find", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: located.tab.id), arguments: ["text": .string(needle)])) }
        if ctx.services.paneController(for: located.pane) != nil { return find() }
        ctx.services.windows.afterNextContent(in: controller, showing: located.workspace.id, find)
    }

    static func searchable(_ workspaces: [(WorkspaceModel, DaemonService)], titles: TabTitleResolver,
                           agentTabs: AgentTabStore? = nil) -> [GlobalSearchPage.Tab] {
        let adoptedByTab = GlobalSearchChatWiring.adoptedSessionByTab(agentTabs?.adoptions)
        var result: [GlobalSearchPage.Tab] = [], titles = titles
        for (workspace, daemon) in workspaces {
            let connection = daemon.store.hasLiveTree ? daemon.connection : nil
            titles.workspaceName = AgentChatTabTitle.workspaceName(workspace)
            for screen in workspace.screens {
                for pane in screen.panes {
                    for tab in pane.tabs where !tab.dead {
                        let isTerminal = tab.kind == .pty && tab.remote == nil
                        let terminal: (@Sendable () async -> [String]?)? = isTerminal ? connection.map { c in let target = TerminalTextSearch.Target(tabID: tab.id, surface: tab.surface, connection: c); return { await TerminalTextSearch.lines(of: target) } } : nil
                        let name = titles.title(tab)
                        let source = GlobalSearchCorpus.Source(
                            tabID: tab.id, title: searchText(name, of: tab, in: workspace), terminal: terminal,
                            agent: isTerminal && daemon.isLocal ? agentSession(of: tab) : nil,
                            disconnected: isTerminal && terminal == nil, local: daemon.isLocal)
                        result.append(GlobalSearchPage.Tab(
                            source: source, title: name, located: LocatedTab(tab: tab, pane: pane, workspace: workspace),
                            acpmuxSessionID: tab.agentSession?.session ?? agentTabs?.session(of: tab.id),
                            harnessSessionID: tab.agent?.harnessSessionID ?? adoptedByTab[tab.id]))
                    }
                }
            }
        }
        return result
    }

    /// The text a title match looks in: the tab's shown title, its
    /// workspace's name, and a browser's address. Not a terminal's folder
    /// (the shown title of one its shell has not titled): one folder word
    /// would match every terminal opened there.
    private static func searchText(_ title: String, of tab: TabModel, in workspace: WorkspaceModel) -> String {
        let name = tab.agentSession == nil && (tab.kind == .pty || tab.kind == .remoteTerminal) ? tab.displayTitle : title
        return [name, workspace.displayName, tab.kind == .browser ? tab.url : nil].compactMap { $0 }.joined(separator: " ")
    }

    private static func agentSession(of tab: TabModel) -> AgentTranscriptText.Session? {
        guard let status = tab.agent, let harness = WindowRules().agentHarness(status.agent),
              let sessionID = status.harnessSessionID else { return nil }
        return AgentTranscriptText.Session(harness: harness, sessionID: sessionID, cwd: tab.cwd)
    }
}
