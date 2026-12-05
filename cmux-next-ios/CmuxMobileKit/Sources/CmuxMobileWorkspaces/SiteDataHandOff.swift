#if os(iOS)
import Foundation
import WebKit

/// The Mac's `site-data` frame (PROTOCOL.md, hq RFD 0089 "Shared sessions"): the cookies and
/// local storage of one browser tab's site, which the person let this iPhone bring over (the
/// page's alert, or Always Allow for that Mac). hostd decides what is in it (the site only, never
/// incognito or the Agents profile, expiry capped at 24 hours, size caps); the phone checks the
/// same bounds again before it sets anything (``bounded(pageURL:now:)``) and puts it in the Mac's
/// own data store (`MacSignIns.dataStore(for:)`) before the page's first load. Nothing goes back to
/// the Mac. No value is ever printed: its descriptions and mirror say only counts.
struct SiteDataHandOff: Decodable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    struct Cookie: Decodable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        var name: String
        var value: String
        var domain: String
        var path: String
        var expiresMs: Int64?
        var secure: Bool
        var httpOnly: Bool
        var sameSite: String?

        enum CodingKeys: String, CodingKey { case name, value, domain, path, expiresMs, secure, httpOnly, sameSite }

        init(name: String, value: String, domain: String, path: String = "/", expiresMs: Int64? = nil,
             secure: Bool = false, httpOnly: Bool = false, sameSite: String? = nil) {
            (self.name, self.value, self.domain, self.path) = (name, value, domain, path)
            (self.expiresMs, self.secure, self.httpOnly, self.sameSite) = (expiresMs, secure, httpOnly, sameSite)
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            value = try c.decode(String.self, forKey: .value)
            domain = try c.decode(String.self, forKey: .domain)
            path = try c.decodeIfPresent(String.self, forKey: .path) ?? "/"
            expiresMs = try c.decodeIfPresent(Int64.self, forKey: .expiresMs)
            secure = try c.decodeIfPresent(Bool.self, forKey: .secure) ?? false
            httpOnly = try c.decodeIfPresent(Bool.self, forKey: .httpOnly) ?? false
            sameSite = try c.decodeIfPresent(String.self, forKey: .sameSite)
        }

        var description: String { "Cookie(<redacted> on \(domain))" }
        var debugDescription: String { description }
        var customMirror: Mirror { Mirror(self, children: ["domain": domain, "path": path, "expiresMs": expiresMs as Any], displayStyle: .struct) }
    }

    struct StorageArea: Decodable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        var origin: String
        var items: [[String]]

        var description: String { "StorageArea(\(origin), \(items.count) items)" }
        var debugDescription: String { description }
        var customMirror: Mirror { Mirror(self, children: ["origin": origin, "items": items.count], displayStyle: .struct) }
    }

    var v: Int
    var site: String
    var cookies: [Cookie]
    var localStorage: [StorageArea]

    enum CodingKeys: String, CodingKey { case v, site, cookies, localStorage }

    init(v: Int = 1, site: String, cookies: [Cookie], localStorage: [StorageArea] = []) {
        (self.v, self.site, self.cookies, self.localStorage) = (v, site, cookies, localStorage)
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decode(Int.self, forKey: .v)
        site = try c.decode(String.self, forKey: .site)
        cookies = try c.decodeIfPresent([Cookie].self, forKey: .cookies) ?? []
        localStorage = try c.decodeIfPresent([StorageArea].self, forKey: .localStorage) ?? []
    }

    var description: String { "SiteDataHandOff(\(site), \(cookies.count) cookies, \(localStorage.count) origins)" }
    var debugDescription: String { description }
    var customMirror: Mirror {
        Mirror(self, children: ["site": site, "cookies": cookies.count, "origins": localStorage.count], displayStyle: .struct)
    }

    /// The longest a handed-over cookie lives on this iPhone (hostd caps it too).
    static let maxLifetime: TimeInterval = 24 * 60 * 60
    /// hostd's caps (`site_data.rs`): more than this is not a hand-off.
    static let maxCookies = 300
    static let maxStorageItems = 1_000
    static let maxBytes = 2 * 1024 * 1024

    static func decode(_ data: Data) -> SiteDataHandOff? {
        guard data.count <= maxBytes * 2 else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let handOff = try? decoder.decode(SiteDataHandOff.self, from: data), handOff.v == 1 else { return nil }
        return handOff
    }

    /// Whether a cookie Domain (or a host) is `site` or below it.
    static func on(_ domain: String, site: String) -> Bool {
        let host = domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let site = site.lowercased()
        return !host.isEmpty && !site.isEmpty && (host == site || host.hasSuffix("." + site))
    }

    /// What this iPhone sets, checked again here: nothing unless the page `pageURL` is on the
    /// handed site; only cookies whose Domain is that site or below it, unexpired, expiring at the
    /// latest 24 hours from `now` (a session cookie stays a session cookie), and only storage of
    /// http(s) origins on it. Nil when nothing is left or it is over hostd's caps.
    func bounded(pageURL: URL, now: Date = Date()) -> SiteDataHandOff? {
        guard v == 1, let scheme = pageURL.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = pageURL.host(percentEncoded: false), Self.on(host, site: site),
              cookies.count <= Self.maxCookies else { return nil }
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let capMs = nowMs + Int64(Self.maxLifetime * 1000)
        var kept: [Cookie] = []
        var bytes = 0
        for var cookie in cookies where !cookie.name.isEmpty && Self.on(cookie.domain, site: site) {
            if let expires = cookie.expiresMs {
                guard expires > nowMs else { continue }
                cookie.expiresMs = min(expires, capMs)
            }
            bytes += cookie.name.utf8.count + cookie.value.utf8.count + cookie.domain.utf8.count + cookie.path.utf8.count
            kept.append(cookie)
        }
        var areas: [StorageArea] = []
        var items = 0
        for area in localStorage {
            guard let origin = URL(string: area.origin), let originScheme = origin.scheme?.lowercased(),
                  ["http", "https"].contains(originScheme),
                  let originHost = origin.host(percentEncoded: false), Self.on(originHost, site: site) else { continue }
            let pairs = area.items.filter { $0.count == 2 }
            guard !pairs.isEmpty else { continue }
            items += pairs.count
            bytes += pairs.reduce(0) { $0 + $1[0].utf8.count + $1[1].utf8.count }
            areas.append(StorageArea(origin: area.origin, items: pairs))
        }
        guard items <= Self.maxStorageItems, bytes <= Self.maxBytes, !(kept.isEmpty && areas.isEmpty) else { return nil }
        return SiteDataHandOff(v: v, site: site, cookies: kept, localStorage: areas)
    }

    /// Each cookie as WebKit sets it: HttpOnly, Secure and SameSite as the Mac had them.
    var httpCookies: [HTTPCookie] {
        cookies.compactMap { cookie in
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: cookie.name, .value: cookie.value, .domain: cookie.domain, .path: cookie.path,
            ]
            if let ms = cookie.expiresMs { properties[.expires] = Date(timeIntervalSince1970: Double(ms) / 1000) }
            if cookie.secure { properties[.secure] = "TRUE" }
            if cookie.httpOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            switch cookie.sameSite?.lowercased() {
            case "lax": properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax.rawValue
            case "strict": properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict.rawValue
            // `none`: WebKit's default for a cookie without a policy.
            default: break
            }
            return HTTPCookie(properties: properties)
        }
    }

    /// A document-start script that fills each handed origin's `localStorage` once per tab
    /// (keys the page already has are kept).
    var storageScript: String? {
        let areas = localStorage.filter { !$0.items.isEmpty }
        guard !areas.isEmpty,
              let json = try? JSONSerialization.data(withJSONObject: Dictionary(
                  areas.map { ($0.origin, $0.items.filter { $0.count == 2 }) }, uniquingKeysWith: { a, _ in a }),
                                                       options: [.withoutEscapingSlashes, .sortedKeys]),
              let text = String(data: json, encoding: .utf8) else { return nil }
        return """
        (() => { try {
          const items = (\(text))[location.origin];
          if (!items || sessionStorage.getItem("__cmuxSiteData")) return;
          for (const [k, v] of items) { if (localStorage.getItem(k) === null) localStorage.setItem(k, v); }
          sessionStorage.setItem("__cmuxSiteData", "1");
        } catch (_) {} })();
        """
    }

    /// Puts it in `webView`'s data store; returns once the cookies are set (or the load moved on).
    @MainActor
    func apply(to webView: WKWebView, isCurrent: @MainActor () -> Bool = { true }) async {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        for cookie in httpCookies {
            guard isCurrent() else { return }
            await store.setCookie(cookie)
        }
        guard isCurrent() else { return }
        if let storageScript {
            webView.configuration.userContentController.addUserScript(
                WKUserScript(source: storageScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
    }
}
#endif
