import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct SiteChromeColorsTests {
    @Test func keySeparatesAppearanceAndPortAndIgnoresBlankURLs() throws {
        let site = try #require(URL(string: "https://News.YCombinator.com/item?id=42"))
        #expect(SiteChromeColors.key(for: site, dark: true) == "d:news.ycombinator.com")
        #expect(SiteChromeColors.key(for: site, dark: false) == "l:news.ycombinator.com")

        let devA = try #require(URL(string: "http://localhost:3000/app"))
        let devB = try #require(URL(string: "http://localhost:5173/app"))
        #expect(SiteChromeColors.key(for: devA, dark: true) == "d:localhost:3000")
        #expect(SiteChromeColors.key(for: devB, dark: true) == "d:localhost:5173")

        #expect(SiteChromeColors.key(for: try #require(URL(string: BrowserNewTabPage.chromiumURL)), dark: true) == nil)
        #expect(SiteChromeColors.key(for: try #require(URL(string: "about:blank")), dark: true) == nil)
    }

    @Test func persistsPerProfileToDiskAndKeepsIncognitoInMemory() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "site-chrome-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let otr = OffTheRecordProfiles()
        let regular = BrowserProfileID(rawValue: UUID())
        let incognito = otr.begin()
        let url = try #require(URL(string: "https://example.com/docs"))

        let writer = SiteChromeColors(directory: dir, offTheRecord: otr)
        writer.record(0xFF22_3344, for: url, profile: regular, dark: true)
        writer.record(0xFFEE_FFEE, for: url, profile: regular, dark: false)
        writer.record(0xFFAA_BBCC, for: url, profile: incognito, dark: true)
        #expect(writer.color(for: url, profile: incognito, dark: true) == 0xFFAA_BBCC)

        // Allow the serialized background write task to finish before reloading.
        for _ in 0..<20 {
            let file = dir.appending(path: regular.rawValue.uuidString + ".json")
            if FileManager.default.fileExists(atPath: file.path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: incognito.rawValue.uuidString + ".json").path))

        let reader = SiteChromeColors(directory: dir, offTheRecord: otr)
        await reader.load(regular)
        await reader.load(incognito)
        #expect(reader.color(for: url, profile: regular, dark: true) == 0xFF22_3344)
        #expect(reader.color(for: url, profile: regular, dark: false) == 0xFFEE_FFEE)
        #expect(reader.color(for: url, profile: incognito, dark: true) == nil)
    }

    /// Disabled, not changed: #76900 added this test and, in the same change, the chrome's always-nil
    /// `activeSiteChromeARGB` it reads. It comes back when adaptive site coloring is turned on.
    @Test(.disabled("adaptive site coloring is off since #76900: BrowserChromeView.activeSiteChromeARGB is always nil"))
    func chromeRetainsSiteColorAcrossHibernationWakeAndDeferredStandIn() throws {
        let url = try #require(URL(string: "https://news.ycombinator.com/"))
        let stores = BrowserSharedStores.inMemory()
        let profile = BrowserProfileID.default
        let isDark = ThemeScope.app.tokens.isDark
        stores.siteChrome.record(0xFFFF_FFFF, for: url, profile: profile, dark: isDark)

        // 1. Deferred stand-in (cold relaunch before Chromium boots) resolves persisted color on frame 0.
        let deferred = DeferredBrowserTab(id: .random(), engine: .cef, profile: profile, url: url, title: "Hacker News",
                                          restoresPage: true, siteChrome: stores.siteChrome)
        let chrome = BrowserChromeView(tab: deferred)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        chrome.frame = window.contentLayoutRect
        window.contentView = chrome
        let state = BrowserChromeTabState()
        chrome.bind(deferred, state: state)
        chrome.layoutSubtreeIfNeeded()
        #expect(chrome.activeSiteChromeARGB == 0xFFFF_FFFF)

        // 2. Hibernated tab preserves its exact color even if distinct from the store.
        let asleepState = BrowserTabState(url: url, title: "Hacker News")
        let hibernated = HibernatedBrowserTab(id: .random(), engine: .cef, profile: profile, state: asleepState,
                                              favicon: nil, restoreState: .chromium(""),
                                              pageChromeARGB: 0xFF11_2233, siteChrome: stores.siteChrome,
                                              snapshot: { nil })
        chrome.bind(hibernated, state: state)
        #expect(chrome.activeSiteChromeARGB == 0xFF11_2233)

        // 3. Waking engine tab starts on nil / about:blank while holding wakingAddress: color must not drop.
        let waking = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(profile: profile, initialURL: nil))
        state.rememberSiteChrome(0xFF11_2233, for: url)
        chrome.bind(waking, state: state)
        chrome.holdAddress(whileWaking: asleepState)
        #expect(chrome.activeSiteChromeARGB == 0xFF11_2233)
        BrowserPageRetirement(tab: waking, chrome: chrome).retire()
    }
}
