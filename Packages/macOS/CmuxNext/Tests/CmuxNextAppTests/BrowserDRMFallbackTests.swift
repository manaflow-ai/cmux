import CmuxNextBrowser
import CmuxNextBrowserTabs
import CmuxNextSettings
import Foundation
import Testing

/// T5: Spotify stops after its clear lead in a Chromium tab (no VMP signing: the licence server
/// refuses the key), and so does every site whose Widevine licence enforces VMP. A Chromium tab whose
/// page reports that failure moves to WebKit in place, and the site is learned, unless the person
/// chose Chromium for it.
struct BrowserDRMFallbackTests {
    private let spotify = URL(string: "https://open.spotify.com/track/1")
    private let licence = BrowserProtectedMedia(keySystem: "com.widevine.alpha", reason: "license-http-403")
    private let refusal = BrowserProtectedMedia(keySystem: "com.widevine.alpha")

    private func move(_ media: BrowserProtectedMedia, mode: BrowserDRMFallback = .learned, chromium: Bool = true, pinned: Bool = false,
                      reopened: Bool = false, agent: Bool = false, inPlace: Bool = true, incognito: Bool = false, rule: BrowserDefaultEngine? = nil,
                      url: URL? = URL(string: "https://listen.tidal.com/album/1")) -> BrowserDRMFailureMove {
        BrowserDRMFailureMove(media: media, mode: mode, engineIsChromium: chromium, enginePinned: pinned, alreadyReopened: reopened,
                              agentDriven: agent, movesInPlace: inPlace, offTheRecord: incognito, siteEngine: rule, url: url)
    }

    @Test func aLicenceFailureOnAnUnlistedSiteMovesAndIsLearned() {
        let made = move(licence)
        #expect(made.swaps)
        #expect(made.learnedHost == "listen.tidal.com")
        #expect(move(licence, url: spotify).learnedHost == "open.spotify.com")
    }

    @Test func aRefusedKeySystemMovesInEveryModeAndIsLearnedOnlyWhenLearning() {
        #expect(move(refusal, mode: .off).swaps)
        #expect(move(refusal, mode: .off).learnedHost == nil)
        #expect(move(refusal, mode: .knownSites).learnedHost == nil)
        #expect(move(refusal, mode: .learned).learnedHost == "listen.tidal.com")
    }

    @Test func aLicenceFailureDoesNothingUnlessTheFallbackLearns() {
        #expect(move(licence, mode: .off) == move(licence, chromium: false))
        #expect(!move(licence, mode: .off).swaps)
        #expect(!move(licence, mode: .knownSites).swaps)
        #expect(move(licence, mode: .knownSites).learnedHost == nil)
    }

    @Test func thePersonsChoiceWins() {
        for made in [move(licence, pinned: true), move(licence, rule: .chromium), move(licence, chromium: false),
                     move(BrowserProtectedMedia(keySystem: "org.w3.clearkey", reason: "update-rejected"))] {
            #expect(!made.swaps)
            #expect(made.learnedHost == nil)
        }
    }

    @Test func aTabMovesOnceAndAnAgentsTabMovesOnlyInPlace() {
        #expect(!move(licence, reopened: true).swaps)
        #expect(move(licence, reopened: true).learnedHost == "listen.tidal.com")
        #expect(move(licence, agent: true).swaps)  // same tab id: the agent keeps its tab
        #expect(!move(licence, agent: true, inPlace: false).swaps)  // a new tab would take the page from the agent
        #expect(move(licence, agent: true, inPlace: false).learnedHost == "listen.tidal.com")
    }

    @Test func anIncognitoTabMovesButNothingIsWrittenDown() {
        #expect(move(licence, incognito: true).swaps)
        #expect(move(licence, incognito: true).learnedHost == nil)
        #expect(move(licence, url: URL(string: "file:///tmp/a.html")).learnedHost == nil)
    }

    @Test(arguments: [("off", BrowserDRMFallback.off), ("knownSites", .knownSites), ("learned", .learned), (nil, .learned), ("bogus", .learned)])
    func theVariantNamesTheMode(_ variant: String?, _ mode: BrowserDRMFallback) {
        #expect(BrowserDRMFallback(variant: variant) == mode)
    }

    @Test func onlyTheCookiesTheHostIsSentCarryOver() {
        let cookies = [("sp_dc", ".spotify.com"), ("sp_t", "open.spotify.com"), ("other", "accounts.spotify.com"),
                       ("g", ".google.com"), ("bad", "")].map {
            BrowserCookie(name: $0.0, value: "v", domain: $0.1, path: "/", expires: nil, secure: true, httpOnly: true, sameSite: nil)
        }
        #expect(BrowserEngineSwapCookies.sent(to: "open.spotify.com", from: cookies).map(\.name) == ["sp_dc", "sp_t"])
    }
}
