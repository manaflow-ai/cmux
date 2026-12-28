import CmuxNextBrowser
import CmuxNextBrowserTabs
import CmuxNextSettings
import Foundation
import Testing

/// https://github.com/manaflow-ai/cmux/issues/45018: open.spotify.com typed on a Chromium New Tab page stayed in
/// Chromium ("Playback of protected content is not enabled"): `browser.siteEngines` was read only when a tab was
/// made with a URL. A Chromium tab that arrives at a WebKit site fresh (its first web page, or a typed address)
/// now reopens in WebKit; one a sign-in redirect took there, or a popup that keeps `window.opener`, stays.
///
/// A Google result clicked in the same tab (a link, or Google's server redirect) reached Spotify from another site and
/// stayed in Chromium, where Spotify's license server answers nothing and playback stops after the clear lead (the
/// in-tree try4 report, 2026-11-30). A tab that enters a WebKit site from a page no WebKit rule covers now moves too;
/// a sign-in's authorization request and its return still stay.
@MainActor @Suite(.serialized) struct BrowserSiteEngineFollowerTests {
    final class Host {
        var reopened: [(url: URL, background: Bool)] = []
        var tab: BrowserSiteEngineFollower.Tab? = .init(enginePinned: false, alreadyReopened: false, shown: true)
        lazy var follower = BrowserSiteEngineFollower(rules: { BrowserSiteEngines.fallback }, mode: { .learned }, tab: { [unowned self] _ in tab },
                                                      reopen: { [unowned self] _, url, background in reopened.append((url, background)) })
    }

    static let spotify = URL(string: "https://open.spotify.com/")!
    static let album = URL(string: "https://open.spotify.com/album/0jgRjaxbK29djrWFc8qcTN")!

    static func page(_ start: String, kind: BrowserEngineKind = .cef) -> (MockBrowserTab, BrowserEntry) {
        let page = MockBrowserEngine(kind: kind).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: start)))
        page.load(URL(string: start)!)
        return (page, BrowserEntry(tab: page))
    }

    static func settle() async { for _ in 0..<8 { await Task.yield() } }

    @Test func spotifyTypedOnTheChromiumNewTabPageReopensInWebKit() async {
        let host = Host()
        let (page, entry) = Self.page(BrowserNewTabPage.chromiumURL)
        defer { entry.close() }
        host.follower.follow(entry.state, page: page)
        host.follower.typedCommit(page)
        page.load(Self.spotify)
        await Self.settle()
        #expect(host.reopened.map(\.url) == [Self.spotify], "the tab moved to WebKit once: \(host.reopened)")
        #expect(host.reopened.first?.background == false, "the shown tab's WebKit tab takes its place in front")
    }

    @Test func aRestoredSpotifyTabReopensInWebKitBehindWhenHidden() async {
        let host = Host()
        host.tab?.shown = false
        let (page, entry) = Self.page("https://open.spotify.com/track/1")
        defer { entry.close() }
        host.follower.follow(entry.state, page: page)
        await Self.settle()
        #expect(host.reopened.map(\.url.absoluteString) == ["https://open.spotify.com/track/1"])
        #expect(host.reopened.first?.background == true, "a hidden tab's move does not take selection or focus")
    }

    @Test func aSignInRedirectFromAnotherSiteStaysInChromium() async {
        let host = Host()
        let (page, entry) = Self.page("https://example.com/")
        defer { entry.close() }
        host.follower.follow(entry.state, page: page)
        await Self.settle()
        page.load(URL(string: "https://accounts.spotify.com/authorize?client_id=x")!)
        await Self.settle()
        #expect(host.reopened.isEmpty, "the redirect keeps example.com's Chromium cookies: \(host.reopened)")
    }

    @Test func aSearchResultClickedInTheSameTabReopensInWebKit() async {
        let host = Host()
        let (page, entry) = Self.page("https://www.google.com/search?q=spotify+album")
        defer { entry.close() }
        host.follower.follow(entry.state, page: page)
        await Self.settle()
        page.load(Self.album)
        await Self.settle()
        #expect(host.reopened.map(\.url) == [Self.album], "a link from a search page entered Spotify: \(host.reopened)")
        #expect(host.reopened.first?.background == false)
    }

    /// Google's result link and a short link both answer with a redirect: the engine reports one navigation that
    /// starts on another site and commits at Spotify.
    @Test func aServerRedirectIntoSpotifyReopensInWebKit() async {
        let host = Host()
        let (page, entry) = Self.page("https://news.example/story")
        defer { entry.close() }
        host.follower.follow(entry.state, page: page)
        await Self.settle()
        let hop = page.makeNavigationID()
        page.simulate(.started(hop, url: URL(string: "https://www.google.com/url?q=https://open.spotify.com/album/0jgRjaxbK29djrWFc8qcTN")!))
        page.simulate(.redirected(hop, url: URL(string: "https://spotify.link/abc")!))
        page.simulate(.redirected(hop, url: Self.album))
        page.simulate(.committed(hop, url: Self.album))
        page.simulate(.finished(hop))
        await Self.settle()
        #expect(host.reopened.map(\.url) == [Self.album], "the redirect committed at Spotify from another site: \(host.reopened)")
    }

    /// Log in with Spotify on another site, then Continue with Google on Spotify's sign-in page: every leg stays with the
    /// cookies the sign-in set in Chromium, including Google's answer coming back to Spotify from another site. Once
    /// the sign-in has returned, a search result into Spotify moves again.
    @Test func everyLegOfASignInStaysAndTheNextArrivalMoves() async {
        for first in ["https://accounts.spotify.com/authorize?client_id=x&response_type=code&redirect_uri=https%3A%2F%2Fexample.com%2Fcallback",
                      // Signed out, Spotify answers the authorize request with a redirect to its sign-in page, which carries it.
                      "https://accounts.spotify.com/login?continue=https%3A%2F%2Faccounts.spotify.com%2Fauthorize%3Fclient_id%3Dx"
                          + "%26response_type%3Dcode%26redirect_uri%3Dhttps%253A%252F%252Fexample.com%252Fcallback"] {
            let host = Host()
            let (page, entry) = Self.page("https://example.com/")
            host.follower.follow(entry.state, page: page)
            await Self.settle()
            for leg in [first,
                        "https://accounts.spotify.com/login",
                        "https://accounts.google.com/o/oauth2/v2/auth?client_id=g&response_type=code"
                            + "&redirect_uri=https%3A%2F%2Faccounts.spotify.com%2Flogin%2Fgoogle%2Fredirect",
                        "https://accounts.google.com/signin/v2/challenge/pwd",
                        "https://accounts.spotify.com/login/google/redirect?code=c&state=s",
                        "https://accounts.spotify.com/authorize/accept",
                        "https://example.com/callback?code=c2&state=s2"] {
                page.load(URL(string: leg)!)
                await Self.settle()
            }
            #expect(host.reopened.isEmpty, "the sign-in's legs keep their Chromium cookies: \(host.reopened)")
            page.load(URL(string: "https://www.google.com/search?q=spotify")!)
            await Self.settle()
            page.load(Self.album)
            await Self.settle()
            #expect(host.reopened.map(\.url) == [Self.album], "the sign-in returned: a search result into Spotify moves")
            entry.close()
        }
    }

    /// A sign-in that Spotify's authorize request redirected straight to its sign-in page, from another site.
    @Test func aSignInPageCarryingTheRequestStaysInChromium() async {
        let host = Host()
        let (page, entry) = Self.page("https://example.com/")
        defer { entry.close() }
        host.follower.follow(entry.state, page: page)
        await Self.settle()
        page.load(URL(string: "https://accounts.spotify.com/en/login?continue=https%3A%2F%2Faccounts.spotify.com%2Fauthorize%3Fclient_id%3Dx")!)
        await Self.settle()
        #expect(host.reopened.isEmpty, "the sign-in page carries example.com's request: \(host.reopened)")
    }

    @Test func aPageWithinTheSiteAChromiumTabStaysOnStays() async {
        let host = Host()
        let (page, entry) = Self.page("https://example.com/")
        defer { entry.close() }
        host.follower.follow(entry.state, page: page)
        await Self.settle()
        page.load(URL(string: "https://accounts.spotify.com/authorize?client_id=x")!)
        await Self.settle()
        page.load(Self.album)
        await Self.settle()
        #expect(host.reopened.isEmpty, "a link from Spotify to Spotify did not enter the site: \(host.reopened)")
    }

    @Test func aPopupThatKeepsItsOpenerStaysInChromium() async {
        let host = Host()
        let (page, entry) = Self.page(BrowserNewTabPage.blankURL)
        defer { entry.close() }
        host.follower.keepsOpener(page)
        host.follower.follow(entry.state, page: page)
        page.load(Self.spotify)
        await Self.settle()
        #expect(host.reopened.isEmpty)
    }

    @Test func aPinnedReopenedOrWebKitTabStays() async {
        for tab in [BrowserSiteEngineFollower.Tab(enginePinned: true, alreadyReopened: false, shown: true),
                    BrowserSiteEngineFollower.Tab(enginePinned: false, alreadyReopened: true, shown: true)] {
            let host = Host()
            host.tab = tab
            let (page, entry) = Self.page(BrowserNewTabPage.chromiumURL)
            host.follower.follow(entry.state, page: page)
            page.load(Self.spotify)
            await Self.settle()
            #expect(host.reopened.isEmpty, "\(tab)")
            entry.close()
        }
        let host = Host()
        let (page, entry) = Self.page(BrowserNewTabPage.blankURL, kind: .webkit)
        defer { entry.close() }
        host.follower.follow(entry.state, page: page)
        page.load(Self.spotify)
        await Self.settle()
        #expect(host.reopened.isEmpty, "a WebKit tab is already there")
    }

    @Test func aStandInMovesOnceWhenItBecomesItsDaemonTab() async {
        let host = Host()
        host.tab = nil
        let (page, entry) = Self.page(BrowserNewTabPage.chromiumURL)
        defer { entry.close() }
        host.follower.follow(entry.state, page: page)
        page.load(Self.spotify)
        await Self.settle()
        #expect(host.reopened.isEmpty, "no tab yet: the move waits")
        host.tab = .init(enginePinned: false, alreadyReopened: false, shown: true)
        host.follower.follow(entry.state, page: page)
        await Self.settle()
        #expect(host.reopened.map(\.url) == [Self.spotify])
    }

    @Test func otherSitesStayInChromium() async {
        let host = Host()
        let (page, entry) = Self.page(BrowserNewTabPage.chromiumURL)
        defer { entry.close() }
        host.follower.follow(entry.state, page: page)
        page.load(URL(string: "https://music.youtube.com/")!)
        await Self.settle()
        #expect(host.reopened.isEmpty)
    }
}
