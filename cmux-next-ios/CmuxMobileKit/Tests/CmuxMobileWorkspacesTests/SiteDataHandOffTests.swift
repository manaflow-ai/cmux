#if os(iOS)
import Foundation
import Testing
import WebKit
@testable import CmuxMobileWorkspaces

/// The Mac's `site-data` frame as the phone reads it, and the bounds it checks again before it
/// sets anything (hostd checks them first): the page's site only, 24 hours at most, session cookies
/// stay session cookies, HttpOnly / Secure / SameSite as the Mac had them, values never printed.
@MainActor @Suite struct SiteDataHandOffTests {
    typealias HandOff = SiteDataHandOff
    typealias Cookie = SiteDataHandOff.Cookie

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var nowMs: Int64 { Int64(now.timeIntervalSince1970 * 1000) }
    let day: Int64 = 24 * 60 * 60 * 1000

    @Test func decodesTheMacsFrame() throws {
        let frame = Data("""
        {"v":1,"site":"github.com","url":"https://github.com/x","handed_at_ms":1,
         "cookies":[{"name":"user_session","value":"secret-value","domain":".github.com","path":"/",
                     "expires_ms":1800000000000,"secure":true,"http_only":true,"same_site":"lax"},
                    {"name":"pref","value":"1","domain":"github.com","path":"/","secure":false,"http_only":false}],
         "local_storage":[{"origin":"https://github.com","items":[["k","v"]]}]}
        """.utf8)
        let handOff = try #require(HandOff.decode(frame))
        #expect(handOff.site == "github.com")
        #expect(handOff.cookies.count == 2)
        #expect(handOff.cookies[0].httpOnly && handOff.cookies[0].secure && handOff.cookies[0].sameSite == "lax")
        #expect(handOff.cookies[0].expiresMs == 1_800_000_000_000)
        #expect(handOff.cookies[1].expiresMs == nil, "a session cookie")
        #expect(handOff.localStorage == [HandOff.StorageArea(origin: "https://github.com", items: [["k", "v"]])])
    }

    @Test func refusesAnotherVersionOrGarbage() {
        #expect(HandOff.decode(Data(#"{"v":2,"site":"a.com","cookies":[]}"#.utf8)) == nil)
        #expect(HandOff.decode(Data("not json".utf8)) == nil)
        #expect(HandOff.decode(Data(count: HandOff.maxBytes * 2 + 1)) == nil, "far over the caps is not read")
    }

    @Test(arguments: [
        ("github.com", "github.com", true), (".github.com", "github.com", true), ("api.github.com", "github.com", true),
        ("GitHub.com", "github.com", true), ("notgithub.com", "github.com", false), ("github.com.evil.com", "github.com", false),
        ("com", "github.com", false), ("", "github.com", false), ("github.com", "", false),
    ])
    func onlyTheSiteAndBelowIt(_ domain: String, _ site: String, _ on: Bool) {
        #expect(HandOff.on(domain, site: site) == on, "\(domain) on \(site)")
    }

    @Test func nothingForAPageOffTheSite() throws {
        let handOff = HandOff(site: "github.com", cookies: [Cookie(name: "s", value: "1", domain: "github.com")])
        #expect(handOff.bounded(pageURL: try #require(URL(string: "https://evil.com/")), now: now) == nil)
        #expect(handOff.bounded(pageURL: try #require(URL(string: "file:///Users/me/github.com")), now: now) == nil)
        #expect(handOff.bounded(pageURL: try #require(URL(string: "https://gist.github.com/")), now: now) != nil)
    }

    @Test func keepsOnlyTheSitesCookies() throws {
        let handOff = HandOff(site: "github.com", cookies: [
            Cookie(name: "a", value: "1", domain: ".github.com"),
            Cookie(name: "b", value: "2", domain: "api.github.com"),
            Cookie(name: "c", value: "3", domain: "google.com"),
            Cookie(name: "d", value: "4", domain: "notgithub.com"),
            Cookie(name: "", value: "5", domain: "github.com"),
        ])
        let page = try #require(URL(string: "https://github.com/"))
        let bounded = try #require(handOff.bounded(pageURL: page, now: now))
        #expect(bounded.cookies.map(\.name) == ["a", "b"])
    }

    @Test func expiryIsCappedAtADayAndSessionCookiesStaySession() throws {
        let handOff = HandOff(site: "example.com", cookies: [
            Cookie(name: "month", value: "1", domain: "example.com", expiresMs: nowMs + 30 * day),
            Cookie(name: "hour", value: "1", domain: "example.com", expiresMs: nowMs + day / 24),
            Cookie(name: "session", value: "1", domain: "example.com"),
            Cookie(name: "expired", value: "1", domain: "example.com", expiresMs: nowMs - 1),
        ])
        let page = try #require(URL(string: "https://example.com/"))
        let bounded = try #require(handOff.bounded(pageURL: page, now: now))
        let byName = Dictionary(uniqueKeysWithValues: bounded.cookies.map { ($0.name, $0) })
        #expect(byName["month"]?.expiresMs == nowMs + day, "capped at 24 hours")
        #expect(byName["hour"]?.expiresMs == nowMs + day / 24, "a shorter life is kept")
        #expect(byName.keys.contains("session") && byName["session"]?.expiresMs == nil, "a session cookie stays one")
        #expect(byName["expired"] == nil)
    }

    @Test func keepsOnlyTheSitesWebStorage() throws {
        let handOff = HandOff(site: "example.com", cookies: [], localStorage: [
            .init(origin: "https://example.com", items: [["theme", "dark"], ["bad"]]),
            .init(origin: "https://app.example.com", items: [["k", "v"]]),
            .init(origin: "https://other.com", items: [["k", "v"]]),
            .init(origin: "file:///example.com", items: [["k", "v"]]),
        ])
        let page = try #require(URL(string: "https://example.com/"))
        let bounded = try #require(handOff.bounded(pageURL: page, now: now))
        #expect(bounded.localStorage.map(\.origin) == ["https://example.com", "https://app.example.com"])
        #expect(bounded.localStorage[0].items == [["theme", "dark"]], "only key-value pairs")
    }

    @Test func overTheCapsOrEmptyIsNothing() throws {
        let page = try #require(URL(string: "https://example.com/"))
        let many = (0...HandOff.maxCookies).map { Cookie(name: "c\($0)", value: "1", domain: "example.com") }
        #expect(HandOff(site: "example.com", cookies: many).bounded(pageURL: page, now: now) == nil)
        let big = Cookie(name: "big", value: String(repeating: "x", count: HandOff.maxBytes + 1), domain: "example.com")
        #expect(HandOff(site: "example.com", cookies: [big]).bounded(pageURL: page, now: now) == nil)
        let items = (0...HandOff.maxStorageItems).map { ["k\($0)", "v"] }
        #expect(HandOff(site: "example.com", cookies: [], localStorage: [.init(origin: "https://example.com", items: items)])
            .bounded(pageURL: page, now: now) == nil)
        #expect(HandOff(site: "example.com", cookies: [Cookie(name: "c", value: "1", domain: "other.com")])
            .bounded(pageURL: page, now: now) == nil, "nothing left")
    }

    @Test func webKitGetsTheMacsFlags() throws {
        let handOff = HandOff(site: "example.com", cookies: [
            Cookie(name: "strict", value: "1", domain: "example.com", expiresMs: nowMs + day, secure: true, httpOnly: true, sameSite: "strict"),
            Cookie(name: "lax", value: "1", domain: "example.com", path: "/app", sameSite: "Lax"),
            Cookie(name: "none", value: "1", domain: "example.com", secure: true, sameSite: "none"),
        ])
        let cookies = Dictionary(uniqueKeysWithValues: handOff.httpCookies.map { ($0.name, $0) })
        let strict = try #require(cookies["strict"])
        #expect(strict.isSecure && strict.isHTTPOnly && strict.sameSitePolicy == .sameSiteStrict)
        #expect(strict.expiresDate == Date(timeIntervalSince1970: Double(nowMs + day) / 1000))
        let lax = try #require(cookies["lax"])
        #expect(!lax.isSecure && !lax.isHTTPOnly && lax.sameSitePolicy == .sameSiteLax && lax.path == "/app")
        #expect(lax.isSessionOnly, "no expiry: a session cookie")
        #expect(try #require(cookies["none"]).sameSitePolicy == nil)
    }

    @Test func neverPrintsAValue() throws {
        let handOff = HandOff(site: "example.com", cookies: [Cookie(name: "session", value: "secret-value", domain: "example.com")],
                              localStorage: [.init(origin: "https://example.com", items: [["token", "secret-token"]])])
        var dumped = ""
        dump(handOff, to: &dumped)
        for text in [String(describing: handOff), String(reflecting: handOff), "\(handOff.cookies)",
                     String(describing: handOff.localStorage), dumped] {
            #expect(!text.contains("secret-value") && !text.contains("secret-token") && !text.contains("session="), "\(text)")
        }
    }

    @Test func theStorageScriptFillsOnlyMissingKeysOncePerTab() throws {
        let handOff = HandOff(site: "example.com", cookies: [],
                              localStorage: [.init(origin: "https://example.com", items: [["theme", "dark"]])])
        let script = try #require(handOff.storageScript)
        #expect(script.contains(#""https://example.com":[["theme","dark"]]"#))
        #expect(script.contains("localStorage.getItem(k) === null"))
        #expect(script.contains("sessionStorage.getItem(\"__cmuxSiteData\")"))
        #expect(HandOff(site: "example.com", cookies: []).storageScript == nil)
    }

    @Test func setsTheCookiesInTheWebViewsStore() async throws {
        let store = WKWebsiteDataStore.nonPersistent()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        let webView = WKWebView(frame: .zero, configuration: configuration)
        let handOff = HandOff(site: "example.com", cookies: [
            Cookie(name: "session", value: "v", domain: "example.com", expiresMs: nowMs + day, secure: true, httpOnly: true, sameSite: "lax"),
        ], localStorage: [.init(origin: "https://example.com", items: [["k", "v"]])])
        await handOff.apply(to: webView)
        let cookies = await store.httpCookieStore.allCookies()
        #expect(cookies.map(\.name) == ["session"])
        #expect(cookies.first?.isHTTPOnly == true)
        #expect(webView.configuration.userContentController.userScripts.count == 1)

        let other = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        await handOff.apply(to: other, isCurrent: { false })
        #expect(other.configuration.userContentController.userScripts.isEmpty, "a load that moved on sets nothing")
    }
}
#endif
