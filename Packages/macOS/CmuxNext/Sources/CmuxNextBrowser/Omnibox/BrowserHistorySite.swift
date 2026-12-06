public import Foundation

/// One site of the browser history: its pages' visits summed by host (with its port, `www.` dropped), http and
/// https only. New Tab's short text completes from these ("gm" to gmail.com; AgentPaneOmnibar.sites, webviews
/// newtab/siteCompletion.ts).
public nonisolated struct BrowserHistorySite: Sendable, Equatable {
    public var host: String
    /// The site's latest visit was over https; an http-only site (a local dev server) opens over http.
    public var secure: Bool
    public var typed: Int
    public var visits: Int
    public var last: Date

    public init(host: String, secure: Bool, typed: Int, visits: Int, last: Date) {
        self.host = host
        self.secure = secure
        self.typed = typed
        self.visits = visits
        self.last = last
    }

    /// `entries` summed per site, in no order. An IPv6 host is left out: its address has no short prefix to type.
    static func sum(_ entries: some Sequence<BrowserHistoryEntry>) -> [BrowserHistorySite] {
        var byHost: [String: BrowserHistorySite] = [:]
        for entry in entries {
            guard let scheme = entry.url.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  var host = entry.url.host()?.lowercased(), !host.isEmpty, !host.contains(":") else { continue }
            if host.hasPrefix("www.") { host.removeFirst(4) }
            if let port = entry.url.port { host += ":\(port)" }
            var site = byHost[host] ?? BrowserHistorySite(host: host, secure: scheme == "https", typed: 0, visits: 0, last: .distantPast)
            site.typed += entry.typedCount
            site.visits += entry.visitCount
            if entry.lastVisit > site.last {
                site.last = entry.lastVisit
                site.secure = scheme == "https"
            }
            byHost[host] = site
        }
        return Array(byHost.values)
    }
}
