import CmuxHomeCore
import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextAgentLanes
import CmuxNextBrowser
import CmuxNextBrowserCore
import CmuxNextDaemon
import CmuxNextPalette
import CmuxNextWindowRules
import Foundation

/// Search All Windows (⌥⌘F): opens a palette page that searches as you type
/// across every tab on every machine, in all windows and in workspaces no
/// window shows: tab titles and places, terminal history and screens,
/// transcripts of Claude Code and Codex sessions in terminals on this Mac,
/// loaded browser pages' text, markdown and code file tabs' files,
/// agent chats (open, closed, evicted and remote/peer acpmux sessions plus
/// indexed local harness chats), and Home/Chief conversations. An optional
/// `text` argument (the CLI's) is the starting query. Choosing a match shows
/// its tab (or opens the chat), runs Find for terminal, page and file text, and
/// scrolls to the matching message in agent chats. An empty query lists the
/// open tabs, the active workspace's first.
enum GlobalSearchHandlers {
    static func bind(into registry: ActionRegistry, context ctx: AppActionContext) {
        registry.bind("globalSearch", invoke: { invocation in
            let query = invocation["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let services = ctx.services
            let tabs = searchable(ordered(services.machines.allWorkspaces, first: ctx.activeWindow?.state.workspaceID),
                                  titles: TabTitleResolver(services: services),
                                  agentTabs: services.agentTabs,
                                  texts: { textSources(of: $0, services: services) })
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

    /// `workspaces` with workspace `first` (the active window's) at the front, the rest in their order.
    static func ordered(_ workspaces: [(WorkspaceModel, DaemonService)], first: String?) -> [(WorkspaceModel, DaemonService)] {
        guard let first else { return workspaces }
        return workspaces.filter { $0.0.id == first } + workspaces.filter { $0.0.id != first }
    }

    /// A tab's text beyond its terminal and transcript: a loaded browser page's text (read in an
    /// isolated world, no gesture), a markdown or code file tab's file (from its machine).
    @MainActor
    static func textSources(of tab: TabModel, services: AppServices) -> [GlobalSearchCorpus.TextSource] {
        let id = tab.id
        if tab.kind == .browser {
            guard services.cache.existingBrowser(id) != nil else { return [] }
            return [GlobalSearchCorpus.TextSource(origin: .page) { @MainActor [weak services] in
                guard let page = services?.cache.existingBrowser(id)?.tab,
                      case .string(let text)? = try? await page.evaluate(pageTextScript, world: .isolated, gesture: .cmux)
                else { return nil }
                return GlobalSearchCorpus.lines(text)
            }]
        }
        let key = FilePageHandlers.providerKey(id, services)
        guard let kind = FilePageKind.allCases.first(where: { LocalPageTab.page(of: key) == $0.page }) else { return [] }
        return [GlobalSearchCorpus.TextSource(origin: .file) { @MainActor [weak services] in
            guard let services else { return nil }
            return await FilePageHandlers.service(kind, services).searchLines(key)
        }]
    }

    /// A page's visible text, as classic's index read it (400,000 characters at most).
    static let pageTextScript = "(() => { const b = document.body; return b ? String(b.innerText || '').slice(0, 400000) : ''; })()"

    static func searchable(_ workspaces: [(WorkspaceModel, DaemonService)], titles: TabTitleResolver,
                           agentTabs: AgentTabStore? = nil,
                           texts: (TabModel) -> [GlobalSearchCorpus.TextSource] = { _ in [] }) -> [GlobalSearchPage.Tab] {
        let adoptedByTab = GlobalSearchChatWiring.adoptedSessionByTab(agentTabs?.adoptions)
        var result: [GlobalSearchPage.Tab] = [], titles = titles
        for (workspace, daemon) in workspaces {
            let connection = daemon.connection
            titles.workspaceName = AgentChatTabTitle.workspaceName(workspace)
            for screen in workspace.screens {
                for pane in screen.panes {
                    for tab in pane.tabs where !tab.dead {
                        let isTerminal = tab.kind == .pty && tab.remote == nil
                        let terminal = isTerminal ? connection.map { TerminalTextSearch.Target(tabID: tab.id, surface: tab.surface, connection: $0) } : nil
                        let name = titles.title(tab)
                        var source = GlobalSearchCorpus.Source(
                            tabID: tab.id, title: searchText(name, of: tab, in: workspace), terminal: terminal,
                            agent: isTerminal && daemon.isLocal ? agentSession(of: tab) : nil,
                            disconnected: isTerminal && terminal == nil, local: daemon.isLocal)
                        source.texts = texts(tab)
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
