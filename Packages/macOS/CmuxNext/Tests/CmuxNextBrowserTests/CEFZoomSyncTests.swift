import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// https://github.com/manaflow-ai/cmux/issues/78889: sites stuck at 90% though nobody zoomed them. The profile's
/// Chromium Preferences (`partition.per_host_zoom_levels`) held one Cmd-- step for github.com, mail.google.com,
/// about:blank and more. Chromium's `SetZoomLevel` stores a level for the host of the tab's *committed* document
/// (`HostZoomMapImpl::SetZoomLevelForWebContents`), and cmux sent each site's level as soon as a load to it
/// started (``SiteZoomFollower`` follows the tab's address, which names the destination at the load's start):
/// the level of the site being opened was stored for the page being left, a new tab's about:blank or the site
/// before. Chromium then applied it by itself to every later page of that site, while cmux showed 100%.
@MainActor @Suite(.serialized, .closesItsWindows) struct CEFZoomSyncTests {
    static let browser: Int32 = 5

    /// A zoom cmux sets while a load to another site is on its way (the destination's level) waits for the
    /// destination's commit: the page being left never hears it.
    @Test func aSitesZoomIsNeverSentToThePageBeingLeft() throws {
        let (tab, runtime) = try Self.liveTab()
        runtime.handle(Self.committed("https://github.com/manaflow-ai/cmux"))
        ZoomSpyShim.calls = []

        tab.load(try #require(URL(string: "https://mail.google.com/mail/u/0/")))
        tab.setZoom(0.9) // the follower: mail.google.com's stored level, at the load's start
        #expect(ZoomSpyShim.calls.isEmpty, "github.com, still the committed page, heard mail.google.com's level: \(ZoomSpyShim.calls)")
        #expect(tab.state.zoom == 0.9, "the chrome shows the destination's level at once")

        runtime.handle(Self.committed("https://mail.google.com/mail/u/0/"))
        #expect(ZoomSpyShim.calls == [ZoomSpyShim.Call(browser: Self.browser, level: CEFZoom.level(forFactor: 0.9))])
    }

    /// A new tab's zoom (a duplicate's, a restored record's) is never sent to its browser's blank first
    /// document, which stored it for about:blank; its first commit hears it.
    @Test func aNewBrowsersZoomWaitsForItsFirstCommit() throws {
        let (tab, runtime) = try Self.liveTab(zoomBeforeBrowser: 0.9)
        #expect(ZoomSpyShim.calls.isEmpty, "the blank first document heard a zoom: \(ZoomSpyShim.calls)")
        tab.setZoom(0.8)
        #expect(ZoomSpyShim.calls.isEmpty, "nothing committed yet: \(ZoomSpyShim.calls)")

        runtime.handle(Self.committed("https://docs.google.com/document/d/1"))
        #expect(ZoomSpyShim.calls == [ZoomSpyShim.Call(browser: Self.browser, level: CEFZoom.level(forFactor: 0.8))])
    }

    /// A commit on another site tells Chromium the tab's level, 100% too: a level Chromium stored for the site
    /// before (the polluted profiles of the report) is replaced as soon as the site shows, instead of zooming
    /// it forever. Another page of the same site hears nothing: Chromium has the level already.
    @Test func aCommitOnAnotherSiteReplacesTheLevelChromiumStoredForIt() throws {
        let (_, runtime) = try Self.liveTab()
        runtime.handle(Self.committed("https://app.ramp.com/"))
        runtime.handle(Self.committed("https://cmux.com/"))
        #expect(ZoomSpyShim.calls == [ZoomSpyShim.Call(browser: Self.browser, level: 0), ZoomSpyShim.Call(browser: Self.browser, level: 0)])
        runtime.handle(Self.committed("https://cmux.com/blog"))
        #expect(ZoomSpyShim.calls.count == 2, "the same site's next page wrote the profile again: \(ZoomSpyShim.calls)")
    }

    /// A tab Chromium opened (a popup cmux adopted after its load began) may never hear its first commit's
    /// load start: its address, which Chromium reports only at a commit, stands in, so its zoom applies.
    @Test func anAddressCommitStandsInForAMissedLoadStart() throws {
        let (tab, runtime) = try Self.liveTab()
        runtime.handle(CEFShimEvent(kind: 4, browser: Self.browser, request: 0, a: 0, b: 0, s1: "https://accounts.google.com/", s2: ""))
        #expect(ZoomSpyShim.calls == [ZoomSpyShim.Call(browser: Self.browser, level: 0)])
        tab.setZoom(1.1)
        #expect(ZoomSpyShim.calls.last == ZoomSpyShim.Call(browser: Self.browser, level: CEFZoom.level(forFactor: 1.1)))
    }

    /// The person zooming a page that shows (Cmd-+, Cmd--, the menu) applies at once.
    @Test func aZoomOnTheCommittedPageAppliesAtOnce() throws {
        let (tab, runtime) = try Self.liveTab()
        runtime.handle(Self.committed("https://github.com/"))
        ZoomSpyShim.calls = []
        tab.setZoom(1.25)
        #expect(ZoomSpyShim.calls == [ZoomSpyShim.Call(browser: Self.browser, level: CEFZoom.level(forFactor: 1.25))])
    }

    // MARK: The rule alone

    @Test func theRuleSendsOnlyForTheCommittedDocument() {
        var sync = CEFZoomSync()
        #expect(sync.zoomChanged(0.9, navigating: false) == nil, "nothing committed")
        #expect(sync.owed)
        #expect(sync.documentCommitted(URL(string: "https://github.com/"), zoom: 0.9) == CEFZoom.level(forFactor: 0.9))
        #expect(!sync.owed)
        #expect(sync.documentCommitted(URL(string: "https://github.com/pulls"), zoom: 0.9) == nil, "same site: Chromium has it")
        #expect(sync.zoomChanged(1, navigating: true) == nil)
        #expect(sync.documentCommitted(URL(string: "https://github.com/issues"), zoom: 1) == 0, "same site, but a level waited")
        #expect(sync.documentCommitted(URL(string: "https://cmux.com/"), zoom: 0.9) == CEFZoom.level(forFactor: 0.9), "another site")
        #expect(sync.zoomChanged(1.1, navigating: false) == CEFZoom.level(forFactor: 1.1))
        #expect(sync.zoomChanged(0.8, navigating: true) == nil, "a load to another site is on its way")
        #expect(sync.loadEnded(zoom: 0.8, onCommittedSite: false) == nil, "the address still names the site that never committed")
        #expect(sync.loadEnded(zoom: 1.1, onCommittedSite: true) == CEFZoom.level(forFactor: 1.1), "back on the committed site: its level")
        #expect(sync.loadEnded(zoom: 1.1, onCommittedSite: true) == nil, "sent once")
        sync.browserCreated()
        #expect(sync.zoomChanged(1, navigating: false) == nil, "a new browser's blank document")
    }

    @Test func siteKeysAreChromiumsHostOrSpec() {
        #expect(CEFZoomSync.siteKey(URL(string: "https://GitHub.com/a")) == "github.com")
        #expect(CEFZoomSync.siteKey(URL(string: "about:blank")) == "about:blank")
        #expect(CEFZoomSync.siteKey(nil) == nil)
    }

    /// Middle-clicking a link on a zoomed site opens a background tab with no BrowserChromeView /
    /// SiteZoomFollower. Before this fix, the background tab's first commit sent 100% (`0.0`) to Chromium's
    /// HostZoomMap, resetting the visible opener tab to 100% until the follower later snapped it back.
    @Test func backgroundTabCommitOnZoomedHostNeverResetsOpenerZoom() throws {
        let (opener, runtime, host) = try Self.liveTabWithHost()
        runtime.handle(Self.committed("https://github.com/manaflow-ai/cmux"))
        opener.setZoom(1.5)
        runtime.stores.siteZoom.set(1.5, host: "github.com", profile: .default)
        ZoomSpyShim.calls = []

        // Background tab (middle-click / Cmd-click / popup): created with default 1.0 zoom and no chrome.
        let child = Self.attachedTab(browser: 6, in: host, runtime: runtime)
        child.startsAdoptedLoad(to: try #require(URL(string: "https://github.com/manaflow-ai/cmux/pulls")))
        runtime.handle(Self.committed("https://github.com/manaflow-ai/cmux/pulls", browser: 6))

        #expect(child.state.zoom == 1.5, "background tab adopts the site's stored zoom synchronously at commit")
        #expect(ZoomSpyShim.calls == [ZoomSpyShim.Call(browser: 6, level: CEFZoom.level(forFactor: 1.5))],
                "must never send 0.0 (100%) for a zoomed host: \(ZoomSpyShim.calls)")
    }

    /// An adopted background tab that receives an initial `about:blank` or empty `.address` before its real
    /// URL ignores the blank address, then applies the site's stored zoom on its first real `.address` commit.
    @Test func adoptedTabIgnoresInitialBlankAndUsesSiteZoomOnAddressCommit() throws {
        let (_, runtime, host) = try Self.liveTabWithHost()
        runtime.stores.siteZoom.set(1.25, host: "github.com", profile: .default)
        ZoomSpyShim.calls = []

        let child = Self.attachedTab(browser: 6, in: host, runtime: runtime)
        runtime.handle(.address(browser: 6, url: ""))
        runtime.handle(.address(browser: 6, url: "about:blank"))
        #expect(ZoomSpyShim.calls.isEmpty, "initial blank addresses must not send zoom: \(ZoomSpyShim.calls)")
        #expect(!child.zoomSync.committed)

        runtime.handle(.address(browser: 6, url: "https://github.com/issues"))
        #expect(child.state.zoom == 1.25)
        #expect(ZoomSpyShim.calls == [ZoomSpyShim.Call(browser: 6, level: CEFZoom.level(forFactor: 1.25))])
    }

    /// Cross-host commits (direct navigation or server-side redirect) arrive synchronously before
    /// SiteZoomFollower's async ObservationLoop runs. Reconciling at commit prevents flashing 100% -> 150%
    /// when entering a zoomed site and prevents flashing 150% -> 100% when leaving one for an unzoomed site.
    @Test func crossHostCommitReconcilesBeforeAsyncFollowerRuns() throws {
        let (tab, runtime) = try Self.liveTab()
        runtime.stores.siteZoom.set(1.5, host: "github.com", profile: .default)
        runtime.handle(Self.committed("https://example.com/"))
        ZoomSpyShim.calls = []

        // Commit directly onto zoomed github.com (simulating redirect or commit before ObservationLoop ticks).
        runtime.handle(Self.committed("https://github.com/manaflow-ai/cmux"))
        #expect(tab.state.zoom == 1.5)
        #expect(ZoomSpyShim.calls == [ZoomSpyShim.Call(browser: Self.browser, level: CEFZoom.level(forFactor: 1.5))],
                "must not flash 100% before SiteZoomFollower wakes: \(ZoomSpyShim.calls)")

        // Commit from zoomed github.com onto unzoomed docs.example.com before SiteZoomFollower wakes.
        ZoomSpyShim.calls = []
        runtime.handle(Self.committed("https://docs.example.com/"))
        #expect(tab.state.zoom == 1.0)
        #expect(ZoomSpyShim.calls == [ZoomSpyShim.Call(browser: Self.browser, level: 0)],
                "must not flash 150% onto unzoomed site: \(ZoomSpyShim.calls)")
    }

    /// A cancelled provisional navigation to another zoomed site must not leak the cancelled destination's
    /// owed zoom onto the committed site when the load ends before SiteZoomFollower wakes up.
    @Test func cancelledCrossHostLoadDoesNotLeakDestinationZoomOnLoadEnd() throws {
        let (tab, runtime) = try Self.liveTab()
        runtime.stores.siteZoom.set(1.5, host: "github.com", profile: .default)
        runtime.stores.siteZoom.set(0.9, host: "mail.google.com", profile: .default)
        runtime.handle(Self.committed("https://github.com/"))
        ZoomSpyShim.calls = []

        tab.load(try #require(URL(string: "https://mail.google.com/")))
        tab.setZoom(0.9) // SiteZoomFollower saw provisional URL
        #expect(ZoomSpyShim.calls.isEmpty)

        // Load aborts without committing (ERR_ABORTED = -3); tab URL returns to github.com before SiteZoomFollower wakes.
        runtime.handle(.loadError(browser: Self.browser, code: -3, text: "ERR_ABORTED", url: "https://mail.google.com/", chromiumInterstitial: false))
        runtime.handle(.loadingState(browser: Self.browser, loading: false, canGoBack: false, canGoForward: false, visibleURL: "https://github.com/"))
        #expect(tab.state.zoom == 1.5)
        #expect(ZoomSpyShim.calls.allSatisfy { $0.level == CEFZoom.level(forFactor: 1.5) },
                "cancelled mail.google.com zoom (0.9) leaked onto github.com: \(ZoomSpyShim.calls)")
    }

    /// Live hidden tabs follow SiteZoomLevels changes without redundant Chromium IPCs when a sibling already
    /// applied the level, and Reset Zoom for All Sites resets hidden tabs on other hosts too.
    @Test func hiddenTabsFollowSiteZoomChangesAndResetAll() throws {
        let (tab1, runtime, host) = try Self.liveTabWithHost()
        let tab2 = Self.attachedTab(browser: 6, in: host, runtime: runtime)
        let tab3 = Self.attachedTab(browser: 7, in: host, runtime: runtime)
        runtime.handle(Self.committed("https://github.com/a", browser: Self.browser))
        runtime.handle(Self.committed("https://github.com/b", browser: 6))
        runtime.handle(Self.committed("https://docs.google.com/1", browser: 7))

        // Zoom docs.google.com to 1.25 while tab3 is on it.
        tab3.setZoom(1.25)
        runtime.stores.siteZoom.set(1.25, host: "docs.google.com", profile: .default)
        ZoomSpyShim.calls = []

        // Zoom github.com on tab1 to 1.5: tab1 sends to Chromium, hidden tab2 updates Swift state with 0 extra IPCs.
        tab1.setZoom(1.5)
        runtime.stores.siteZoom.set(1.5, host: "github.com", profile: .default)
        #expect(tab2.state.zoom == 1.5)
        #expect(ZoomSpyShim.calls == [ZoomSpyShim.Call(browser: Self.browser, level: CEFZoom.level(forFactor: 1.5))],
                "sibling already updated Chromium HostZoomMap: \(ZoomSpyShim.calls)")

        // Reset Zoom for All Sites: both github.com and hidden docs.google.com reset to 1.0.
        ZoomSpyShim.calls = []
        runtime.stores.siteZoom.resetAll()
        #expect(tab1.state.zoom == 1.0)
        #expect(tab2.state.zoom == 1.0)
        #expect(tab3.state.zoom == 1.0)
        #expect(ZoomSpyShim.calls.contains(ZoomSpyShim.Call(browser: 7, level: 0)),
                "hidden tab on docs.google.com must reset its host in Chromium: \(ZoomSpyShim.calls)")
    }

    /// Cold-start persisted SiteZoom file not yet read from disk: first commit waits for the file read
    /// rather than sending a premature 100% reset that flashes Chromium back and forth.
    @Test func coldStartCommitWaitsForPersistedSiteZoomFileBeforeSending() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cef-site-zoom-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"github.com":1.5}"#.utf8).write(to: directory.appending(path: SiteZoomLevels.fileName(for: .default)))

        let offTheRecord = OffTheRecordProfiles()
        let stores = BrowserSharedStores(
            offTheRecord: offTheRecord,
            siteSettings: SiteSettingsRegistry(persistence: { _ in MemorySitePermissionPersistence() }, offTheRecord: offTheRecord),
            siteZoom: SiteZoomLevels(directory: directory, offTheRecord: offTheRecord),
            siteChrome: SiteChromeColors(directory: nil, offTheRecord: offTheRecord),
            httpCredentials: ForgettingHTTPCredentialStore())
        let (tab, runtime) = try Self.liveTab(stores: stores)

        runtime.handle(Self.committed("https://github.com/manaflow-ai/cmux"))
        #expect(ZoomSpyShim.calls.isEmpty, "must wait for persisted SiteZoom file instead of flashing 0.0: \(ZoomSpyShim.calls)")

        await stores.siteZoom.load(.default)
        #expect(tab.state.zoom == 1.5)
        #expect(ZoomSpyShim.calls == [ZoomSpyShim.Call(browser: Self.browser, level: CEFZoom.level(forFactor: 1.5))])
    }

    // MARK: Rig

    /// A tab whose browser (5) was created in a live window; `zoomBeforeBrowser` is set before its creation.
    static func liveTab(zoomBeforeBrowser: Double? = nil, stores: BrowserSharedStores? = nil) throws -> (CEFTab, CEFRuntime) {
        let (tab, runtime, _) = try liveTabWithHost(zoomBeforeBrowser: zoomBeforeBrowser, stores: stores)
        return (tab, runtime)
    }

    static func liveTabWithHost(zoomBeforeBrowser: Double? = nil, stores: BrowserSharedStores? = nil) throws -> (CEFTab, CEFRuntime, CEFPaneHost) {
        let root = FileManager.default.temporaryDirectory.appending(path: "cef-zoom-\(UUID().uuidString)", directoryHint: .isDirectory)
        ZoomSpyShim.calls = []
        let runtime = CEFRuntime(shim: try ZoomSpyShim.library(), storage: CEFProfileStorage(root: root))
        if let stores { runtime.adopt(stores: stores, signInCallbacks: CEFSignInCallbacks()) }
        ZoomSpyShim.runtimes.append(runtime)
        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default), runtime: runtime)
        runtime.hosts[host.key] = host
        let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        tab.contentView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        host.add(tab)
        if let zoomBeforeBrowser { tab.setZoom(zoomBeforeBrowser) }
        host.ensureCreated(tab)
        let request = try #require(runtime.pendingWindows.keys.first)
        runtime.handle(.afterCreated(browser: browser, request: request, window: 1))
        try #require(tab.browserID == browser)
        return (tab, runtime, host)
    }

    static func attachedTab(browser id: Int32, in host: CEFPaneHost, runtime: CEFRuntime) -> CEFTab {
        let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        host.add(tab)
        runtime.register(tab, browser: id)
        return tab
    }

    /// Chromium committed a main-frame document at `url` (`CMUX_SHIM_LOAD_START`).
    static func committed(_ url: String, browser id: Int32 = browser) -> CEFShimEvent {
        CEFShimEvent(kind: 8, browser: id, request: 0, a: 0, b: 0, s1: url, s2: "")
    }
}

/// Stand-in shim: `cmux_shim_set_zoom_level` records each call, `cmux_shim_create_window` reports the browser
/// started; every other function does nothing.
private nonisolated enum ZoomSpyShim {
    struct Call: Equatable { let browser: Int32; let level: Double }
    nonisolated(unsafe) static var calls: [Call] = [] // test-only, main thread (the suite is serialized)
    /// Tabs hold their runtime unowned and may outlive a test's locals: every runtime lives on.
    @MainActor static var runtimes: [CEFRuntime] = []

    static func library() throws -> CEFShimLibrary {
        let createWindow: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _, _, _, _, _ in 1 }
        let setZoomLevel: @convention(c) (Int32, Double) -> Void = { browser, level in ZoomSpyShim.calls.append(Call(browser: browser, level: level)) }
        let nothing: @convention(c) () -> Int = { 0 }
        return try CEFShimLibrary.resolving { name in
            switch name {
            case "cmux_shim_create_window": unsafeBitCast(createWindow, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_set_zoom_level": unsafeBitCast(setZoomLevel, to: UnsafeMutableRawPointer.self)
            default: unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
            }
        }
    }
}
