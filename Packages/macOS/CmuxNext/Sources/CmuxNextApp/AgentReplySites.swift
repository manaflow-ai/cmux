import AppKit; import CmuxNextAgentPane; import CmuxNextBrowser; import CmuxNextSettings

/// The App's side of an agent pane's reply links (D4, D6): the settings, and the favicon and
/// title of a linked page from what cmux already holds. A favicon comes only from an open browser
/// tab of the same site whose icon the favicon loader has cached for that tab's profile; nothing
/// is fetched, and a tab of an incognito workspace is never read. A pull request link's hover card
/// reads that pull request with the user's GitHub CLI (``AgentReplyPullRequests``).
@MainActor
struct AgentReplySites {
    let services: AppServices
    var favicons = AgentPaneFaviconPNGs()  // this pane's favicon encodes, kept across requests

    func wire(_ links: AgentPaneReplyLinks) {
        links.copyWork = services.work
        links.settings = { [weak services] in services?.settings?.snapshot.agentPaneReplies ?? .fallback }
        links.sites = { [weak services, favicons] urls in
            services.map { AgentReplySites(services: $0, favicons: favicons).sites(for: urls) } ?? [:]
        }
        links.pullRequest = { url in AgentReplyPullRequests.shared.answer(url) }
        links.cachedPullRequest = { url in AgentReplyPullRequests.shared.answer(url, read: false) }
        links.registerPullRequests = { urls in AgentReplyPullRequests.shared.register(urls) }
    }

    nonisolated struct TabSnapshot: Sendable { let url: URL; let icon: URL?; let title: String; let key: String }
    private nonisolated struct SiteKey: Hashable {
        let scheme: String?, host: String?, port: Int?
        init(_ u: URL) { scheme = u.scheme.map(FirstPartyPageSchemes.asciiLower); host = u.host(percentEncoded: false).map(FirstPartyPageSchemes.asciiLower); port = u.port }
    }

    func sites(for urls: [URL]) -> [URL: AgentPaneReplySite] {
        guard !urls.isEmpty else { return [:] }
        var tabs: [TabSnapshot] = []
        for ws in services.daemon.store.workspaces where !services.windows.isIncognito(workspace: ws) {
            for screen in ws.screens { for pane in screen.panes { for tab in pane.tabs {
                guard let address = tab.url, let url = URL(string: address) else { continue }
                tabs.append(TabSnapshot(url: url, icon: tab.faviconURL.flatMap(URL.init(string:)), title: tab.titleText, key: tab.id))
            }}}
        }
        let profiles = services.browserProfiles, favicons = favicons
        return Self.resolveSites(for: urls, tabs: tabs) { icon, key in
            BrowserFaviconLoader.shared.cachedFavicon(at: icon, profile: profiles.engineProfile(forTab: key)).flatMap(favicons.png)
        }
    }

    nonisolated static func resolveSites(for urls: [URL], tabs: [TabSnapshot], cachedIcon: (URL, String) -> Data?) -> [URL: AgentPaneReplySite] {
        guard !urls.isEmpty, !tabs.isEmpty else { return [:] }
        var bySite = [SiteKey: [Int]](minimumCapacity: tabs.count)
        for i in tabs.indices { bySite[SiteKey(tabs[i].url), default: []].append(i) }
        var out = [URL: AgentPaneReplySite](minimumCapacity: urls.count), seen = Set<URL>(minimumCapacity: urls.count)
        for url in urls where seen.insert(url).inserted {
            guard let bucket = bySite[SiteKey(url)] else { continue }
            let query = url.query, path = url.path(percentEncoded: true)
            var site = AgentPaneReplySite()
            for i in bucket {
                let tab = tabs[i]
                if site.title == nil, !tab.title.isEmpty, tab.url.query == query, tab.url.path(percentEncoded: true) == path { site.title = tab.title }
                if site.iconPNG == nil, let icon = tab.icon { site.iconPNG = cachedIcon(icon, tab.key) }
                if site.title != nil && site.iconPNG != nil { break }
            }
            if site.iconPNG != nil || site.title != nil { out[url] = site }
        }
        return out
    }

    nonisolated static func sameSite(_ a: URL, _ b: URL) -> Bool {
        a.port == b.port && asciiEqualCI(a.scheme, b.scheme) && asciiEqualCI(a.host(percentEncoded: false), b.host(percentEncoded: false))
    }

    nonisolated static func samePage(_ a: URL, _ b: URL) -> Bool {
        sameSite(a, b) && a.query == b.query && a.path(percentEncoded: true) == b.path(percentEncoded: true)
    }

    private nonisolated static func asciiEqualCI(_ a: String?, _ b: String?) -> Bool {
        guard var l = a, var r = b else { return a == nil && b == nil }
        let fast: Bool? = l.withUTF8 { lb in r.withUTF8 { rb in
            if lb.count != rb.count {
                var o: UInt8 = 0; for x in lb { o |= x }; for y in rb { o |= y }
                return (o & 0x80) == 0 ? false : nil
            }
            for i in 0..<lb.count {
                let x = lb[i], y = rb[i]; if ((x | y) & 0x80) != 0 { return nil }
                if ((x >= 0x41 && x <= 0x5A) ? (x | 0x20) : x) != ((y >= 0x41 && y <= 0x5A) ? (y | 0x20) : y) { return false }
            }
            return true
        }}
        return fast ?? (l.lowercased() == r.lowercased())
    }
}
