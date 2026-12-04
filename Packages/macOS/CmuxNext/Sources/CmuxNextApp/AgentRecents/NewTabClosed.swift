import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextHistory
import Foundation

/// The New Tab page's Recently Closed section (cx-d0d.60): the newest closed
/// tabs, screens and workspaces from History (`HistoryService.closedEntries`),
/// pushed to every page as they change. A row reopens through History's own
/// path (`HistoryRestorer.reopen`), as History > Recently Closed does.
@MainActor
enum NewTabClosed {
    /// Keeps every page of `tabs` showing the newest closed items. Favicons
    /// are looked up outside the observed read and encoded once per URL, so
    /// a favicon landing elsewhere re-runs nothing.
    static func wire(_ tabs: AgentTabStore, services: AppServices) {
        Task { [weak tabs, weak services] in
            var icons: [String: String] = [:]
            var last: [AgentPaneClosedItem]?
            for await listed in ObservationStream({ [weak services] in services.map(items) ?? [] }) where listed != last {
                guard let tabs, let services else { return }
                last = listed
                let missing = listed.compactMap { item in item.detail.flatMap { a in icons[a] == nil && item.kind == .browser ? URL(string: a).flatMap { services.siteFavicon($0, profile: .default) }.map { (a, $0.cgImage) } : nil } }
                for (a, url) in zip(missing.map(\.0), await services.faviconURLs.dataURLs(missing.map(\.1))) { icons[a] = url } // off main: hang-watch 3cbda935f7
                let shown = listed.map { item in
                    guard item.kind == .browser, let address = item.detail else { return item }
                    var item = item
                    item.icon = icons[address]
                    return item
                }
                // Encoded once here; every page gets the same payload (a251: one encode per page before).
                let list = AgentPaneClosedList(shown)
                tabs.pageChats.closed = list
                for view in Array(tabs.views.values) + tabs.standaloneViews.allObjects { view.recentlyClosed = list }
            }
        }
    }

    /// Reopens the closed item with history id `id`; one gone since the page drew refuses.
    static func reopen(_ id: String, services: AppServices) {
        guard let entry = services.history.closedEntries().first(where: { $0.id == id }), case .closed(let item) = entry.payload else {
            return services.registry.refuse(HistoryAppStrings.entryGone)
        }
        HistoryRestorer(services: services).reopen(item)
    }

    /// The newest closed items, as the page draws them, without favicons:
    /// the daemons' closed history (the only one). Reads the closed-tab
    /// feed's revision, so a close or a reopen redraws the page.
    static func items(_ services: AppServices) -> [AgentPaneClosedItem] {
        _ = services.closedTabs?.changes.revision
        return services.history.closedEntries().sorted { $0.time > $1.time }.lazy.compactMap { entry -> AgentPaneClosedItem? in
            guard case .closed(let item) = entry.payload else { return nil }
            let kind = Self.kind(for: item)
            let detail = item.url ?? item.cwd.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? entry.detail
            return AgentPaneClosedItem(id: entry.id, kind: kind, title: title(entry.title, item.url, item.cwd), detail: detail, closedAt: entry.time,
                                       icon: nil, isAvailable: entry.isAvailable)
        }.prefix(AgentPaneClosedItem.maximumPushed).map(\.self)
    }

    static func kind(for item: CmuxNextHistory.ClosedItem) -> AgentPaneClosedItem.Kind {
        switch item.kind {
        case .terminalTab: .terminal
        case .conversationTab: .agent
        case .browserTab where item.agentSession != nil: .agent
        case .browserTab: .browser
        case .screen: .screen
        case .workspace: .workspace
        }
    }

    /// A title that is only the address or folder (a daemon record keeps no page title) reads
    /// as host and path, or the folder's name, so the row does not repeat its detail.
    static func title(_ title: String, _ url: String?, _ cwd: String?) -> String {
        if title == url, let url = url.flatMap(URL.init(string:)), let host = url.host() {
            return host + (url.path() == "/" ? "" : url.path())
        }
        if title == cwd, let cwd { return (cwd as NSString).lastPathComponent }
        return title
    }
}
