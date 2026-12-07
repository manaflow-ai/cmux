import CmuxAgentBrands
import CmuxNextAgentLanes
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextTabs

/// A tab's name wherever cmux shows it: the tab strip, the sidebar's tab
/// rows and the closed-tab toasts all read it here, so they never disagree.
/// A New Tab page is "New Tab" (or "History"), an agent chat its chat's
/// title, a Home conversation its conversation's, a page or app tab its
/// page's (a diff, Settings), never the `about:blank` address their records
/// carry. Only a browser tab with no title, or one titled with the New Tab
/// or blank page's address, falls back to "New Tab".
@MainActor
struct TabTitleResolver {
    /// Whether a tab shows the New Tab page (`RestoredNewTabPages`: one opened as it, or
    /// one restored after a relaunch that has not shown yet).
    var showsNewTabPage: @MainActor (TabModel) -> Bool
    /// A New Tab page tab's own title (`AgentHistoryPage.title`), if it has one.
    var newTabPageTitle: @MainActor (TabModel) -> String? = { _ in nil }
    /// A subagent pane's own name (``SubagentTabTitles``), nil for any other tab.
    var subagentTitle: @MainActor (TabModel) -> String? = { SubagentTabTitles.shared.title(ofTab: $0.id) }
    /// The untitled names in the app's language, looked up once for every tab this resolver names (`TabTitleWords`).
    var words = TabTitleWords(language: { .module.inAppLanguage }) { $0 == .terminal ? Strings.untitledTerminal : $0 == .browser ? Strings.untitledBrowser : AgentPaneModel.tabTitle }
    /// An agent chat's title before the user names it (`AgentChatTabTitle`).
    var chatTitle: @MainActor (TabModel) -> String = { AgentChatTabTitle.untitled($0.agentSession) }
    var cloudStarts: AgentCloudStartTitles? // what a Cloud chat start's page, and the chat it opened until that has a title, read as
    /// The name of the workspace an asked tab is in, when the caller knows it: an agent chat
    /// with no title yet reads as it (`AgentChatTabTitle`).
    var workspaceName: String?
    /// A Home conversation tab's title (`HomeService.tabTitle(for:)`).
    var conversationTitle: @MainActor (TabModel) -> String = { _ in Strings.untitledBrowser }
    /// The page an app or page tab shows, named and badged like that page.
    var page: @MainActor (TabModel) -> (title: String, icon: TabIcon)? = { _ in nil }
    /// The mark of an agent chat tab whose record does not name its harness yet (a tab just opened on a run): that
    /// run's harness's. It drew the plain chat icon for a frame before its mark, which showed when a chat took its
    /// terminal's cell (Switch to Chat).
    var chatMark: @MainActor (TabModel) -> TabIcon? = { _ in nil }
    /// An incognito browser tab's live title (its daemon record is a placeholder); nil `Bool`: look the tab up.
    var incognitoTitle: @MainActor (TabModel, Bool?) -> String?? = { _, _ in nil }
    /// The Cloud tab a Mac tab shows in place (``CloudFrontedChats``): the Mac tab reads as that chat.
    var fronted: @MainActor (TabModel) -> TabModel? = { _ in nil }
    /// Fallback title for a Mac tab fronting a Cloud chat whose machine is not connected yet (never "New Tab").
    var frontedFallbackTitle: @MainActor (TabModel) -> String? = { _ in nil }

    /// The app's live sources. `workspace`: the one workspace every asked tab is in, when the
    /// caller knows it (a pane snapshot: `RestoredNewTabPages.shows` then looks nothing up).
    init(services: AppServices, workspace: WorkspaceHandle? = nil) {
        let agentTabs = services.agentTabs; cloudStarts = services.cloudStartTitles
        showsNewTabPage = { [weak agentTabs] tab in agentTabs.map { RestoredNewTabPages.shows(tab, in: $0, workspace: workspace) } ?? false }
        newTabPageTitle = { [weak services] tab in services.flatMap { AgentHistoryPage.title(tab.id, machine: $0.agentTabs.daemonListing(tab)?.machineID, $0) } }
        conversationTitle = { [weak services] tab in services?.home.tabTitle(for: tab) ?? Strings.untitledBrowser }
        page = { [weak services] tab in
            guard let services else { return nil }
            // A terminal that takes its chat's place, or gives it back, reads as the conversation meanwhile (`TerminalChatTabs.faces`).
            if let face = services.agentTabs.terminalChat.face(of: tab, machine: services.agentTabs.daemonListing(tab)?.machineID) {
                return (TerminalChatTabs.title(of: face, lane: face.run.flatMap { services.agentLanes.lane($0) }, named: tab.name), face.icon)
            }
            if let app = tab.appTab, let provider = services.apps.pageProvider(appID: app.app),
               let page = services.pages.storeTabItem(tab, page: provider.page) { return page }
            return tab.page != nil ? services.pages.storeTabItem(tab) : nil
        }
        chatMark = { [weak services] tab in
            guard let services, tab.kind == .conversation, (tab.agentSession?.harness ?? "").isEmpty, let run = services.agentTabs.session(of: tab.id) else { return nil }
            return services.agentLanes.lane(run)?.harness.flatMap { AgentBrandCatalog.brand(for: $0) }.map { .agentMark($0.rawValue) }
        }
        fronted = { [weak services] tab in services.flatMap { CloudFrontedChats.shown(by: tab, services: $0) } }
        frontedFallbackTitle = { [weak services] tab in services.flatMap { CloudFrontedChats.fallbackTitle(for: tab, services: $0) } }
        incognitoTitle = { [weak services] tab, known in
            guard let services, tab.kind == .browser, known ?? services.cache.browserTabs.isIncognitoTab(tab.id) else { return nil }
            return .some(services.cache.incognitoDisplay(tab).title)
        }
    }

    /// The agent tabs' New Tab pages and `pages`' page tabs (tests).
    init(agentTabs: AgentTabStore, pages: InternalPageTabStore? = nil) {
        self.init(pages: pages)
        showsNewTabPage = { RestoredNewTabPages.shows($0, in: agentTabs) }
    }

    /// Fixed sources (tests).
    init(newTabPages: Set<String> = [], pages: InternalPageTabStore? = nil) {
        showsNewTabPage = { newTabPages.contains($0.id) }
        if let pages { page = { tab in tab.page != nil ? pages.storeTabItem(tab) : nil } }
    }

    /// Whether `tab` is a New Tab page (an agent tab still on that page).
    func isNewTabPage(_ tab: TabModel) -> Bool {
        tab.agentSession != nil && fronted(tab) == nil && frontedFallbackTitle(tab) == nil && showsNewTabPage(tab)
    }

    /// The name `tab` shows when its program or page gave none (`fallback`
    /// for a terminal, else "Terminal"; looked up only for a terminal that shows it).
    func untitled(_ tab: TabModel, fallback: String? = nil) -> String {
        if tab.agentSession != nil {
            if isNewTabPage(tab) { return cloudStarts?.title(of: tab) ?? newTabPageTitle(tab) ?? words(.browser) } // a Cloud start's page reads as its chat
            // A subagent's pane is a tab on its chat's session: it shows the subagent's own name, never
            // the chat's (Leo 2026-10-30: "subagents shouldn't be tab-named the exact same as the parent").
            if let subagent = subagentTitle(tab) { return subagent } else if let shown = fronted(tab) { return cloudStarts?.title(of: tab, showing: shown, untitled: words(.agent)) ?? chatTitle(shown) } // a Mac tab showing a Cloud chat in place reads as that chat (cmux#55668)
            let title = chatTitle(tab)
            if title == words(.agent), let name = cloudStarts?.title(of: tab) ?? workspaceName.flatMap(AgentChatTabTitle.taskName) { return name }
            return title
        }
        switch tab.kind {
        case .conversation: return conversationTitle(tab)
        case .browser: return words(.browser)
        default: return fallback ?? words(.terminal)
        }
    }

    /// The name `tab` shows.
    func title(_ tab: TabModel) -> String { title(tab, incognito: nil) }

    /// `incognito`: the tab's answer when the caller knows (a sidebar row's workspace: no tab list read, F6).
    func title(_ tab: TabModel, incognito: Bool?) -> String {
        if let shown = fronted(tab) { return cloudStarts?.title(of: tab, showing: shown, untitled: words(.agent)) ?? title(shown, incognito: false) }
        if let fallback = frontedFallbackTitle(tab) { return cloudStarts?.title(of: tab) ?? fallback }
        if let page = page(tab) { return page.title }
        if let incognito = incognitoTitle(tab, incognito) { return incognito ?? words(.browser) }
        return TabItemMapping.shared.title(tab, fallbackTitle: { untitled(tab) }) // only for a tab that shows it
    }
}
