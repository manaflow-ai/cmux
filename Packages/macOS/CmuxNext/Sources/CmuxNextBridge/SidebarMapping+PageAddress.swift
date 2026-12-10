import CmuxNextDaemon
import Foundation

extension SidebarMapping {
    /// A page's path for the hover card's tab rows ("/manaflow-ai/cmux/pull/12"), without its query or
    /// fragment; nil for a root or blank page.
    static func pagePath(_ url: String?) -> String? {
        guard let url, let components = URLComponents(string: url), components.host?.isEmpty == false else { return nil }
        var path = components.path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path.isEmpty || path == "/" ? nil : path
    }

    /// The site's own icon address ("https://github.com/favicon.ico") for a page whose record names no
    /// favicon (a restored tab never loaded); nil for a page that is not http(s), and for a loopback page,
    /// whose icon may belong to another machine's forwarded port (never guessed onto this Mac's).
    public static func siteFavicon(_ url: String?) -> String? {
        guard let url, let components = URLComponents(string: url), let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = components.host?.lowercased(), !host.isEmpty,
              !isLoopback(host) else { return nil }
        var site = URLComponents()
        site.scheme = scheme
        site.host = host
        site.port = components.port
        site.path = "/favicon.ico"
        return site.string
    }

    /// A page's favicon address: the one its record names, else the site's own (`siteFavicon`), so a restored
    /// page that never loaded shows its site and not a bare globe (Leo 2026-11-01: "there's no symbols").
    public static func favicon(_ recorded: String?, page url: String?) -> String? {
        recorded.flatMap { $0.isEmpty ? nil : $0 } ?? siteFavicon(url)
    }

    private static func isLoopback(_ host: String) -> Bool {
        host == "localhost" || host.hasSuffix(".localhost") || host.hasPrefix("127.") || host == "[::1]" || host == "::1" || host == "0.0.0.0"
    }

    /// Whether `tab` is a site page (a browser tab on a host, not a New Tab page): the tabs that show a favicon.
    static func isSite(_ tab: TabModel?, newTabPages: Set<String>) -> Bool {
        guard let tab, tab.kind == .browser, !newTabPages.contains(tab.id) else { return false }
        return pageHost(tab.url) != nil
    }

    /// A page's host for the hover card's tab rows ("github.com"); nil for a blank or local page.
    static func pageHost(_ url: String?) -> String? {
        guard let url, let host = URL(string: url)?.host(), !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}
