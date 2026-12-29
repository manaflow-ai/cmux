#if os(iOS)
import Foundation
import Testing
import WebKit
@testable import CmuxMobileWorkspaces

/// The Mac's `site-data` frame as the phone reads it, and the bounds it checks again before it
/// sets anything (hostd checks them first): the page's site only, each cookie with the Mac's own
/// expiry, session cookies stay session cookies, HttpOnly / Secure / SameSite as the Mac had them,
/// one frame of names and values, values never printed.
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

    /// T45 (Aziz: "Everything should be allowed by default"): hostd hands each cookie with its own
    /// expiry (cmux#75488), and the phone keeps it: no 24-hour cap of its own.
    @Test func eachCookieKeepsTheMacsExpiryAndSessionCookiesStaySession() throws {
        let handOff = HandOff(site: "example.com", cookies: [
            Cookie(name: "month", value: "1", domain: "example.com", expiresMs: nowMs + 30 * day),
            Cookie(name: "hour", value: "1", domain: "example.com", expiresMs: nowMs + day / 24),
            Cookie(name: "session", value: "1", domain: "example.com"),
            Cookie(name: "expired", value: "1", domain: "example.com", expiresMs: nowMs - 1),
        ])
        let page = try #require(URL(string: "https://example.com/"))
        let bounded = try #require(handOff.bounded(pageURL: page, now: now))
        let byName = Dictionary(uniqueKeysWithValues: bounded.cookies.map { ($0.name, $0) })
        #expect(byName["month"]?.expiresMs == nowMs + 30 * day, "the Mac's 30 days, not cut to a day")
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

    /// T45: hostd keeps one limit, the frame (2 MiB of names and values), and dropped its counts
    /// (cmux#75488). The phone keeps the same: any number of cookies and storage items within it.
    @Test func anyNumberOfCookiesAndItemsWithinTheFrame() throws {
        let page = try #require(URL(string: "https://example.com/"))
        let many = (0..<1_000).map { Cookie(name: "c\($0)", value: "1", domain: "example.com") }
        #expect(HandOff(site: "example.com", cookies: many).bounded(pageURL: page, now: now)?.cookies.count == 1_000)
        let items = (0..<5_000).map { ["k\($0)", "v"] }
        let storage = HandOff(site: "example.com", cookies: [], localStorage: [.init(origin: "https://example.com", items: items)])
        #expect(storage.bounded(pageURL: page, now: now)?.localStorage.first?.items.count == 5_000)
    }

    @Test func overTheFrameOrEmptyIsNothing() throws {
        let page = try #require(URL(string: "https://example.com/"))
        let big = Cookie(name: "big", value: String(repeating: "x", count: HandOff.maxBytes + 1), domain: "example.com")
        #expect(HandOff(site: "example.com", cookies: [big]).bounded(pageURL: page, now: now) == nil)
        let half = String(repeating: "x", count: HandOff.maxBytes / 2)
        let shared = HandOff(site: "example.com", cookies: [Cookie(name: "a", value: half, domain: "example.com")],
                             localStorage: [.init(origin: "https://example.com", items: [["k", half]])]).bounded(pageURL: page, now: now)
        #expect(shared?.cookies.count == 1 && shared?.localStorage.isEmpty == true, "they share the frame, the sign-in's cookies first")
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

    /// A page of `https://example.com` in a private store, with no network.
    private func page(_ webView: WKWebView) async throws {
        webView.loadHTMLString("<!doctype html><p>page", baseURL: URL(string: "https://example.com/"))
        for _ in 0..<600 {
            if !webView.isLoading, webView.url != nil { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("the page never loaded")
    }

    private func stored(_ webView: WKWebView, _ area: String, _ key: String) async throws -> String? {
        try await webView.callAsyncJavaScript("return window[area].getItem(key)", arguments: ["area": area, "key": key], contentWorld: .page) as? String
    }

    private func webView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        return WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 600), configuration: configuration)
    }

    /// This iPhone opened the site signed out before: the token the page kept then stayed ("only missing keys"), and a
    /// second Open on iPhone in the same tab brought nothing ("once per tab").
    @Test func theMacsStorageReplacesThePhonesOncePerHandOff() async throws {
        let webView = webView()
        try await page(webView)
        _ = try await webView.callAsyncJavaScript("localStorage.setItem('token','anonymous')", arguments: [:], contentWorld: .page)
        func handOff(_ token: String) -> HandOff {
            HandOff(site: "example.com", cookies: [], localStorage: [.init(origin: "https://example.com", items: [["token", token]])],
                    sessionStorage: [.init(origin: "https://example.com", items: [["tenant", token]])])
        }
        await handOff("first").apply(to: webView)
        try await page(webView)
        #expect(try await stored(webView, "localStorage", "token") == "first")
        #expect(try await stored(webView, "sessionStorage", "tenant") == "first")

        _ = try await webView.callAsyncJavaScript("localStorage.setItem('token','refreshed')", arguments: [:], contentWorld: .page)
        try await page(webView)
        #expect(try await stored(webView, "localStorage", "token") == "refreshed", "the page's own later token stays")

        await handOff("second").apply(to: webView)
        try await page(webView)
        try await page(webView)
        #expect(try await stored(webView, "localStorage", "token") == "second", "a later hand-off counts, the first never returns")
    }

    @Test func noStorageIsNoScript() {
        #expect(HandOff(site: "example.com", cookies: []).storageScript(id: "1") == nil)
        #expect(HandOff(site: "example.com", cookies: [], localStorage: [.init(origin: "https://example.com", items: [])]).storageScript(id: "1") == nil)
    }

    /// `sid` set by the site's own host while signed out, beside the Mac's `.example.com` one: both were sent.
    @Test func aCookieThePhoneKeptSignedOutNeverShadowsTheMacs() async throws {
        let webView = webView()
        let store = webView.configuration.websiteDataStore.httpCookieStore
        func own(_ name: String, _ domain: String) throws -> HTTPCookie {
            try #require(HTTPCookie(properties: [.name: name, .value: "anonymous", .domain: domain, .path: "/", .secure: "TRUE"]))
        }
        for cookie in [try own("sid", "app.example.com"), try own("theme", "app.example.com"), try own("sid", "other.test"), try own("pair", "app.example.com")] {
            await store.setCookie(cookie)
        }
        await HandOff(site: "example.com", cookies: [
            Cookie(name: "sid", value: "good", domain: ".example.com", secure: true),
            Cookie(name: "pair", value: "a", domain: ".example.com", secure: true),
            Cookie(name: "pair", value: "b", domain: "app.example.com", secure: true),
        ]).apply(to: webView)
        let left = Set(await store.allCookies().map { "\($0.name)@\($0.domain)=\($0.value)" })
        #expect(left == ["sid@.example.com=good", "theme@app.example.com=anonymous", "sid@other.test=anonymous",
                         "pair@.example.com=a", "pair@app.example.com=b"])
    }

    /// Every cookie class a sign-in uses, as WebKit keeps it: `__Host-` and `__Secure-` names, host-only and Domain
    /// scope, Path, session and persistent, HttpOnly, Secure and SameSite.
    @Test func webKitKeepsEveryCookieClass() async throws {
        let webView = webView()
        let soon = Int64(Date().timeIntervalSince1970 * 1000) + day
        let all = [
            Cookie(name: "__Host-sid", value: "1", domain: "app.example.com", expiresMs: soon, secure: true, httpOnly: true, sameSite: "lax"),
            Cookie(name: "__Secure-sid", value: "1", domain: ".example.com", expiresMs: soon, secure: true, httpOnly: true, sameSite: "none"),
            Cookie(name: "session", value: "1", domain: "app.example.com", secure: true, httpOnly: true, sameSite: "strict"),
            Cookie(name: "scoped", value: "1", domain: "app.example.com", path: "/api", expiresMs: soon),
            Cookie(name: "empty", value: "", domain: ".example.com", expiresMs: soon),
        ]
        await HandOff(site: "example.com", cookies: all).apply(to: webView)
        let kept = Dictionary(uniqueKeysWithValues: await webView.configuration.websiteDataStore.httpCookieStore.allCookies().map { ($0.name, $0) })
        for cookie in all {
            let got = try #require(kept[cookie.name], "\(cookie.name) was not kept")
            #expect(got.domain == cookie.domain && got.path == cookie.path, "\(cookie.name)")
            #expect(got.isSecure == cookie.secure && got.isHTTPOnly == cookie.httpOnly && got.isSessionOnly == (cookie.expiresMs == nil), "\(cookie.name)")
        }
        #expect(kept["session"]?.sameSitePolicy == .sameSiteStrict && kept["__Host-sid"]?.sameSitePolicy == .sameSiteLax)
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
