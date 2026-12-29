#if canImport(WebKit)
import Foundation
import WebKit

/// The Mac's `site-data` frame (PROTOCOL.md, hq RFD 0089 "Shared sessions"): the cookies and
/// local storage of one browser tab's site, which the person let this iPhone bring over (the
/// page's alert, or Always Allow for that Mac). hostd decides what is in it (the site only, never
/// incognito, each cookie with its own expiry, one frame of at most 2 MiB of names and values);
/// the phone checks the same bounds again before it sets anything (``bounded(pageURL:now:)``) and
/// puts it in the Mac's own data store (`MacSignIns.dataStore(for:)`) before the page's first load.
/// Nothing goes back to the Mac. No value is ever printed: its descriptions and mirror say only counts.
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
    /// The Mac tab's `sessionStorage` (a Mac before 2026-12-27 sends none).
    var sessionStorage: [StorageArea]

    enum CodingKeys: String, CodingKey { case v, site, cookies, localStorage, sessionStorage }

    init(v: Int = 1, site: String, cookies: [Cookie], localStorage: [StorageArea] = [], sessionStorage: [StorageArea] = []) {
        (self.v, self.site, self.cookies, self.localStorage, self.sessionStorage) = (v, site, cookies, localStorage, sessionStorage)
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decode(Int.self, forKey: .v)
        site = try c.decode(String.self, forKey: .site)
        cookies = try c.decodeIfPresent([Cookie].self, forKey: .cookies) ?? []
        localStorage = try c.decodeIfPresent([StorageArea].self, forKey: .localStorage) ?? []
        sessionStorage = try c.decodeIfPresent([StorageArea].self, forKey: .sessionStorage) ?? []
    }

    var description: String { "SiteDataHandOff(\(site), \(cookies.count) cookies, \(localStorage.count) origins)" }
    var debugDescription: String { description }
    var customMirror: Mirror {
        Mirror(self, children: ["site": site, "cookies": cookies.count, "origins": localStorage.count], displayStyle: .struct)
    }

    /// hostd's one limit (`site_data.rs` `MAX_BYTES`): the names and values of one hand-off fit
    /// one frame. No count of cookies or storage items and no shorter life than the Mac's: a paired
    /// phone has the Mac's own reach (T45, Aziz: "Everything should be allowed by default").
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

    /// What this iPhone sets, checked again here as hostd checks it: nothing unless the page
    /// `pageURL` is on the handed site; only cookies whose Domain is that site or below it and that
    /// have not expired, each keeping the Mac's expiry (a session cookie stays a session cookie),
    /// and only storage of http(s) origins on it that fits hostd's one frame (``maxBytes``) with
    /// them. Nil when nothing is left or the cookies alone are over the frame.
    func bounded(pageURL: URL, now: Date = Date()) -> SiteDataHandOff? {
        guard v == 1, let scheme = pageURL.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = pageURL.host(percentEncoded: false), Self.on(host, site: site) else { return nil }
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        var kept: [Cookie] = []
        var bytes = 0
        for cookie in cookies where !cookie.name.isEmpty && Self.on(cookie.domain, site: site) {
            if let expires = cookie.expiresMs, expires <= nowMs { continue }
            bytes += cookie.name.utf8.count + cookie.value.utf8.count + cookie.domain.utf8.count + cookie.path.utf8.count
            kept.append(cookie)
        }
        // Storage takes what the cookies leave: too much of it never costs the page its sign-in.
        guard bytes <= Self.maxBytes else { return nil }
        let session = areas(sessionStorage, bytes: &bytes)
        let local = areas(localStorage, bytes: &bytes)
        guard !(kept.isEmpty && session.isEmpty && local.isEmpty) else { return nil }
        return SiteDataHandOff(v: v, site: site, cookies: kept, localStorage: local, sessionStorage: session)
    }

    /// The areas of the site's http(s) origins that fit in the frame with the `bytes` already taken.
    private func areas(_ storage: [StorageArea], bytes: inout Int) -> [StorageArea] {
        var areas: [StorageArea] = []
        for area in storage {
            guard let origin = URL(string: area.origin), let originScheme = origin.scheme?.lowercased(),
                  ["http", "https"].contains(originScheme),
                  let originHost = origin.host(percentEncoded: false), Self.on(originHost, site: site) else { continue }
            let pairs = area.items.filter { $0.count == 2 }
            guard !pairs.isEmpty else { continue }
            let size = pairs.reduce(0) { $0 + $1[0].utf8.count + $1[1].utf8.count }
            guard bytes + size <= Self.maxBytes else { continue }
            bytes += size
            areas.append(StorageArea(origin: area.origin, items: pairs))
        }
        return areas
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

    /// A document-start script that puts each handed origin's storage in place, once per hand-off
    /// and tab. The Mac's value replaces the phone's: this iPhone may have opened the site signed out
    /// before, and what the page kept then (an anonymous id, an old token) would sign it out again.
    /// `id` names the hand-off: a later one runs again in the same tab, and an earlier one's script,
    /// still in the web view, never puts its old values back.
    func storageScript(id: String) -> String? {
        func table(_ areas: [StorageArea]) -> [String: [[String]]] {
            Dictionary(areas.map { ($0.origin, $0.items.filter { $0.count == 2 }) }.filter { !$0.1.isEmpty }, uniquingKeysWith: { a, _ in a })
        }
        let tables = ["local": table(localStorage), "session": table(sessionStorage)]
        guard tables.values.contains(where: { !$0.isEmpty }),
              let json = try? JSONSerialization.data(withJSONObject: tables, options: [.withoutEscapingSlashes, .sortedKeys]),
              let text = String(data: json, encoding: .utf8) else { return nil }
        return """
        (() => { try {
          const all = \(text), id = "\(id)", key = "__cmuxSiteData";
          const local = all.local[location.origin], session = all.session[location.origin];
          if (!local && !session) return;
          const done = (sessionStorage.getItem(key) || "").split(",");
          if (done.includes(id)) return;
          sessionStorage.setItem(key, done.concat(id).filter(Boolean).join(","));
          const put = (area, items) => { for (const [k, v] of items || []) { try { area.setItem(k, v); } catch (_) {} } };
          put(sessionStorage, session);
          put(localStorage, local);
        } catch (_) {} })();
        """
    }

    /// The phone's own cookies that would shadow a handed one: the same name for the same pages under
    /// another Domain or Path spelling (`example.com` beside `.example.com`). Both would be sent, and
    /// which one a site reads is up to its server: it may be the one it set while this iPhone was
    /// signed out. A pair the Mac itself holds stays a pair.
    func shadowing(_ stored: [HTTPCookie]) -> [HTTPCookie] {
        let handed = Set(cookies.map(Place.init))
        let names = Dictionary(grouping: cookies, by: \.name)
        return stored.filter { old in
            guard Self.on(old.domain, site: site), !handed.contains(Place(old)) else { return false }
            return names[old.name]?.contains { new in
                (Self.on(old.domain, site: Self.host(new.domain)) || Self.on(new.domain, site: Self.host(old.domain)))
                    && (old.path.hasPrefix(new.path) || new.path.hasPrefix(old.path))
            } ?? false
        }
    }

    private static func host(_ domain: String) -> String { domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) }

    /// Where a cookie sits in a store.
    private struct Place: Hashable {
        var name: String, domain: String, path: String
        init(_ cookie: Cookie) { (name, domain, path) = (cookie.name, cookie.domain.lowercased(), cookie.path) }
        init(_ cookie: HTTPCookie) { (name, domain, path) = (cookie.name, cookie.domain.lowercased(), cookie.path) }
    }

    /// Puts it in `webView`'s data store; returns once the cookies are set (or the load moved on).
    @MainActor
    func apply(to webView: WKWebView, isCurrent: @MainActor () -> Bool = { true }) async {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        for cookie in shadowing(await store.allCookies()) {
            guard isCurrent() else { return }
            await store.deleteCookie(cookie)
        }
        for cookie in httpCookies {
            guard isCurrent() else { return }
            await store.setCookie(cookie)
        }
        guard isCurrent() else { return }
        if let storageScript = storageScript(id: UUID().uuidString) {
            webView.configuration.userContentController.addUserScript(
                WKUserScript(source: storageScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
    }
}
#endif
