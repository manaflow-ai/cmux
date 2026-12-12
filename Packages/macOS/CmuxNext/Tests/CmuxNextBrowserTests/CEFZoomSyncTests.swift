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

    // MARK: Rig

    /// A tab whose browser (5) was created in a live window; `zoomBeforeBrowser` is set before its creation.
    static func liveTab(zoomBeforeBrowser: Double? = nil) throws -> (CEFTab, CEFRuntime) {
        let root = FileManager.default.temporaryDirectory.appending(path: "cef-zoom-\(UUID().uuidString)", directoryHint: .isDirectory)
        ZoomSpyShim.calls = []
        let runtime = CEFRuntime(shim: try ZoomSpyShim.library(), storage: CEFProfileStorage(root: root))
        ZoomSpyShim.runtimes.append(runtime)
        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default), runtime: runtime)
        let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        tab.contentView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        host.add(tab)
        if let zoomBeforeBrowser { tab.setZoom(zoomBeforeBrowser) }
        host.ensureCreated(tab)
        let request = try #require(runtime.pendingWindows.keys.first)
        runtime.handle(.afterCreated(browser: browser, request: request, window: 1))
        try #require(tab.browserID == browser)
        return (tab, runtime)
    }

    /// Chromium committed a main-frame document at `url` (`CMUX_SHIM_LOAD_START`).
    static func committed(_ url: String) -> CEFShimEvent {
        CEFShimEvent(kind: 8, browser: browser, request: 0, a: 0, b: 0, s1: url, s2: "")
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
