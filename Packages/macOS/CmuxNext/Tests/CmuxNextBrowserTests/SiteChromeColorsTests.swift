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

    @Test func shellOmnibarFollowsLiveSampledColorWithoutStaleCachePreload() throws {
        let design = DesignSettings.shared
        let savedStyle = design.chromeStyle
        let savedPlacement = design.browserAddressBarLayout
        defer {
            design.chromeStyle = savedStyle
            design.browserAddressBarLayout = savedPlacement
        }
        design.chromeStyle = .shell
        design.browserAddressBarLayout = .separate

        let url = try #require(URL(string: "https://news.ycombinator.com/"))
        let stores = BrowserSharedStores.inMemory()
        let profile = BrowserProfileID.default
        let isDark = ThemeScope.app.tokens.isDark
        // Even with a previously recorded color in the shared store, unloaded tabs must stay neutral.
        stores.siteChrome.record(0xFFFF_FFFF, for: url, profile: profile, dark: isDark)

        // 1. Deferred stand-in (cold relaunch before page renders) stays neutral instead of flashing stale cache.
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
        #expect(chrome.activeSiteChromeARGB == nil)

        // 2. Hibernated tab without a visible snapshot stays neutral; with a snapshot, matches its saved color.
        let asleepState = BrowserTabState(url: url, title: "Hacker News")
        let hibernatedNoSnapshot = HibernatedBrowserTab(id: .random(), engine: .cef, profile: profile, state: asleepState,
                                                        favicon: nil, restoreState: .chromium(""),
                                                        pageChromeARGB: 0xFF11_2233, siteChrome: stores.siteChrome,
                                                        snapshot: { nil })
        chrome.bind(hibernatedNoSnapshot, state: state)
        #expect(chrome.activeSiteChromeARGB == nil)

        let bitmap = try #require(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        let hibernatedWithSnapshot = HibernatedBrowserTab(id: .random(), engine: .cef, profile: profile, state: asleepState,
                                                          favicon: nil, restoreState: .chromium(""),
                                                          pageChromeARGB: 0xFF11_2233, siteChrome: stores.siteChrome,
                                                          snapshot: { bitmap })
        chrome.bind(hibernatedWithSnapshot, state: state)
        #expect(chrome.activeSiteChromeARGB == 0xFF11_2233)

        // 3. Switching to Flat or Compact clears the Shell website chrome override.
        design.chromeStyle = .flat
        chrome.syncToolbarChromeTheme(animated: false)
        #expect(chrome.activeSiteChromeARGB == nil)
    }

    /// A legacy `backdropScript` answer `[r, g, b]` is the color, not an `appearanceScript` tuple whose `bg` is the
    /// number `r`: read as a tuple, a navy page settled white (base red: CEFFirstPaintBaseTests, CEFPageClosingGroundTests).
    @Test func aLegacyRGBAnswerReadsAsTheColorAndATupleAsATuple() {
        let navy: UInt32 = 0xFF0B_2A4A
        let legacy = PageBackground.parseAppearance(from: .array([.number(11), .number(42), .number(74)]), darkCanvasARGB: 0xFF12_1212)
        #expect(legacy.backdrop == navy && legacy.chrome == navy && !legacy.isNullBackdrop)
        let tuple = PageBackground.parseAppearance(from: .array([.array([.number(11), .number(42), .number(74)]), .array([.number(1), .number(2), .number(3)]),
                                                                 .bool(false)]), darkCanvasARGB: 0xFF12_1212)
        #expect(tuple.backdrop == navy && tuple.chrome == 0xFF01_0203 && !tuple.hasViewport)
        let dark = PageBackground.parseAppearance(from: .array([.string("dark"), .null, .bool(true)]), darkCanvasARGB: 0xFF12_1212)
        #expect(dark.backdrop == nil && dark.canvasDark == true && dark.chrome == nil)
    }

    @Test func originKeyMatchesSameOriginAndRejectsCrossOriginOrBlank() throws {
        let a = try #require(URL(string: "https://github.com/manaflow-ai/cmux"))
        let b = try #require(URL(string: "https://GITHUB.COM/manaflow-ai/cmux/pulls"))
        let c = try #require(URL(string: "https://stripe.com/"))
        let localA = try #require(URL(string: "http://localhost:3000/home"))
        let localB = try #require(URL(string: "http://localhost:5173/home"))
        #expect(PageBackground.originKey(for: a) == PageBackground.originKey(for: b))
        #expect(PageBackground.originKey(for: a) != PageBackground.originKey(for: c))
        #expect(PageBackground.originKey(for: localA) != PageBackground.originKey(for: localB))
        #expect(PageBackground.originKey(for: URL(string: "about:blank")) == nil)
        #expect(PageBackground.originKey(for: URL(string: BrowserNewTabPage.chromiumURL)) == nil)
    }
}
