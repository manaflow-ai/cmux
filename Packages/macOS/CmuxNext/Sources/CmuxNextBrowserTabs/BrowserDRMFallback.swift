public import CmuxNextBrowser
public import CmuxNextSettings
public import Foundation
public import WebKit

/// What cmux does when a Chromium tab's protected (DRM) media cannot play: `off`, `knownSites` or
/// `learned` (the default).
///
/// Our Chromium has the Widevine CDM but no VMP signature, so a licence server that enforces VMP
/// refuses it (Spotify plays the clear lead and skips; Netflix, Disney+, Tidal and Apple Music on the
/// web fail the same way). WebKit plays them with FairPlay.
///
/// - `off`: the behavior before the fallback: `browser.siteEngines` picks the engine of a new tab
///   and of a tab's first or typed page; a refused key system reopens the tab in a new WebKit tab.
/// - `knownSites`: also a tab that enters a `browser.siteEngines` WebKit site from another site (a
///   search result, a link, a redirect) moves, except a sign-in's legs (`BrowserSignInLegs`); a move
///   swaps the tab to WebKit in place.
/// - `learned`: also a licence failure the probe reports (`BrowserProtectedMedia`) on any site swaps
///   the tab to WebKit in place and adds its host to `browser.learnedWebKitSites`, which then opens
///   it in WebKit at once, like a site rule.
///
/// The variant switch (Debug Settings > Variants) is the place to pick it at run time once it lands
/// (manaflow-ai/cmux#73278): register `browser.drmFallback` there and pass its value to
/// ``init(variant:)``. Until then the DEV environment variable `CMUX_BROWSER_DRM_FALLBACK` does.
public nonisolated enum BrowserDRMFallback: String, Sendable, CaseIterable {
    case off
    case knownSites
    case learned

    /// The variant named `variant` (`off`, `knownSites`, `learned`); nil or unknown is `learned`.
    public init(variant: String?) {
        self = variant.flatMap(Self.init(rawValue:)) ?? .learned
    }

    /// The process's choice: `CMUX_BROWSER_DRM_FALLBACK`, else `learned`.
    public static let process = BrowserDRMFallback(variant: ProcessInfo.processInfo.environment["CMUX_BROWSER_DRM_FALLBACK"])

    /// A tab that enters a WebKit site from another site moves (not only its first or typed page).
    public var movesOnArrival: Bool { self != .off }
    /// A move keeps the tab and swaps its page to WebKit, rather than opening a new tab.
    public var swapsInPlace: Bool { self != .off }
    /// Licence failures swap the tab and are remembered.
    public var learns: Bool { self == .learned }

    /// The rules a tab's engine is picked by: `read` (`browser.siteEngines`), plus its learned sites
    /// (`browser.learnedWebKitSites`) on WebKit when the fallback learns.
    public func rules(_ read: BrowserSiteEngines) -> BrowserSiteEngines { learns ? read.learning(read.learned) : read }
}

/// What a Chromium tab does when its page reports protected media it could not play. Pure.
///
/// ```swift
/// let move = BrowserDRMFailureMove(media: media, mode: .learned, engineIsChromium: true, enginePinned: false,
///                                  alreadyReopened: false, agentDriven: false, movesInPlace: true, offTheRecord: false,
///                                  siteEngine: nil, url: url)
/// if move.swaps { ... }; if let host = move.learnedHost { ... }
/// ```
public nonisolated struct BrowserDRMFailureMove: Sendable, Equatable {
    /// The tab moves to WebKit at its address.
    public let swaps: Bool
    /// The host to add to `browser.learnedWebKitSites`, nil when nothing is learned.
    public let learnedHost: String?

    /// - Parameters:
    ///   - media: What the page reported.
    ///   - mode: The fallback mode.
    ///   - engineIsChromium: The tab shows its page in Chromium.
    ///   - enginePinned: Someone asked for the tab's engine: their choice wins, nothing moves or is learned.
    ///   - alreadyReopened: The tab moved to WebKit once already: it never moves back and forth.
    ///   - agentDriven: An agent drives the tab. An in-place move keeps the tab's id, so the agent keeps its
    ///     tab; a move that opens a new tab would take the page from under it, so then it stays (the site is
    ///     still learned). `off` keeps the behavior before: a refused key system reopens it anyway.
    ///   - movesInPlace: The move keeps the tab (``BrowserDRMFallback/swapsInPlace`` and a daemon that can).
    ///   - offTheRecord: An incognito tab: it moves, but nothing is written down.
    ///   - siteEngine: The `browser.siteEngines` rule for the page; a Chromium rule is the person's choice.
    ///   - url: The tab's page (its host is learned; only `http` and `https`). Only a licence failure is
    ///     learned: a refused key system (a page that checks for PlayReady, a CDM not installed yet) moves
    ///     the tab but writes nothing down.
    public init(media: BrowserProtectedMedia, mode: BrowserDRMFallback, engineIsChromium: Bool, enginePinned: Bool,
                alreadyReopened: Bool, agentDriven: Bool, movesInPlace: Bool, offTheRecord: Bool, siteEngine: BrowserDefaultEngine?, url: URL?) {
        let eligible = engineIsChromium && media.needsAnotherEngine && !enginePinned && siteEngine != .chromium
        guard eligible, mode.learns || !media.isLicenceFailure else {
            (swaps, learnedHost) = (false, nil)
            return
        }
        swaps = !alreadyReopened && (mode == .off || !agentDriven || movesInPlace)
        let web = ["http", "https"].contains(url?.scheme?.lowercased() ?? "")
        learnedHost = mode.learns && media.isLicenceFailure && !offTheRecord && web ? url?.host()?.lowercased() : nil
    }
}

/// The cookies a Chromium page carries to WebKit when its tab moves engines in place: the ones its
/// host would be sent (host-only cookies of that host, and domain cookies of it or a parent domain),
/// so the site stays signed in. Other sites' cookies stay in Chromium. Pure.
public nonisolated struct BrowserEngineSwapCookies {
    public nonisolated init() {}
    /// The cookies of `cookies` that `host` is sent.
    public static func sent(to host: String, from cookies: [BrowserCookie]) -> [BrowserCookie] {
        let host = host.lowercased()
        return cookies.filter { cookie in
            var domain = cookie.domain.lowercased()
            if domain.hasPrefix(".") { domain.removeFirst() }
            return !domain.isEmpty && (host == domain || host.hasSuffix("." + domain))
        }
    }
}

extension BrowserEngineSwapCookies {
    /// Copies the cookies `page` (Chromium) holds for `url`'s host into `store` (the WebKit profile's), before the
    /// tab's page moves there; a page that cannot list its cookies carries none.
    @MainActor
    public static func carry(from page: any BrowserTab, to url: URL, into store: WKHTTPCookieStore) async {
        guard let host = url.host(), let cookies = try? await page.cookies() else { return }
        for cookie in sent(to: host, from: cookies) {
            if let made = cookie.httpCookie { await store.setCookie(made) }
        }
    }
}
