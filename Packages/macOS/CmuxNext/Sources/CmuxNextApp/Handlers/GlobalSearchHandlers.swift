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
/// Claude Code and Codex transcripts on this Mac, loaded pages, file tabs, agent chats
/// (open, closed, evicted, remote acpmux sessions, indexed local chats) and Home/Chief
/// conversations; `text` (the CLI's) is the starting query, an empty one lists open tabs.
/// A match shows its tab (or chat), runs Find for terminal, page and file text, and
/// scrolls to the matching message in agent chats.
enum GlobalSearchHandlers {
    static func bind(into registry: ActionRegistry, context ctx: AppActionContext) {
        registry.bind("globalSearch", invoke: { invocation in
            let query = invocation["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let services = ctx.services, workspaces = GlobalSearchCorpus.ordered(services.machines.allWorkspaces, first: ctx.activeWindow?.state.workspaceID) { $0.0.id }
            let tabs = searchable(workspaces, titles: TabTitleResolver(services: services), agentTabs: services.agentTabs,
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

    /// A loaded browser page's text, or a markdown or code file tab's file from its machine.
    private static func textSources(of tab: TabModel, services: AppServices) -> [GlobalSearchCorpus.TextSource] {
        let id = tab.id, key = FilePageHandlers.providerKey(id, services)
        if tab.kind == .browser, let page = services.cache.existingBrowser(id)?.tab {
            return [.pageText { @MainActor script in try? await page.evaluate(script, world: .isolated, gesture: .cmux).stringValue }]
        }
        guard let kind = FilePageKind.allCases.first(where: { LocalPageTab.page(of: key) == $0.page }) else { return [] }
        return [.fileText { @MainActor [weak services] in
            guard let services, let (file, machine) = FilePageHandlers.service(kind, services).location(key) else { return nil }
            return try? await FilePageHandlers.service(kind, services).machineFiles(on: machine).read(file, inWorkspace: false).text
        }]
    }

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
                        let terminal: (@Sendable () async -> [String]?)? = isTerminal ? connection.map { c in let target = TerminalTextSearch.Target(tabID: tab.id, surface: tab.surface, connection: c); return { await TerminalTextSearch.lines(of: target) } } : nil
                        let name = titles.title(tab)
                        var source = GlobalSearchCorpus.Source(
                            tabID: tab.id, title: GlobalSearchCorpus.titleText(name, of: tab, in: workspace), terminal: terminal,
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

    private static func agentSession(of tab: TabModel) -> AgentTranscriptText.Session? {
        guard let status = tab.agent, let harness = WindowRules().agentHarness(status.agent),
              let sessionID = status.harnessSessionID else { return nil }
        return AgentTranscriptText.Session(harness: harness, sessionID: sessionID, cwd: tab.cwd)
    }
}
