import AppKit
import CmuxNextBrowser
import struct CmuxNextControl.LaunchFirstPage
import CmuxNextPages
import CmuxNextSettings
import CmuxNextWakeups
import Foundation

/// The app's ``PageChromiumHosting``: cmux's own React pages in CEF tabs, so `browser.defaultEngine`
/// decides their engine as it does for browser tabs. Made once at the composition root
/// (`AppDelegate`) and handed to ``PageWebView/chromiumHosting``.
///
/// Every page shares one off-the-record profile (`CEFEngine.cmuxPageProfile`): like the WebKit
/// pages' non-persistent store, a page keeps nothing on disk, and no profile of the person's (their
/// extensions, cookies) touches a cmux page. Its store keeps a spare Chromium window for the next page.
@MainActor
final class ChromiumPageHost: PageChromiumHosting {
    enum Failure: Error {
        /// The engine made a tab that is not a CEF tab.
        case notChromium
        /// The Chromium browser was not created (CEF failed to start, or the tab closed).
        case browserNotCreated
    }

    private let cef: CEFEngine
    private let enginePreference: @MainActor () -> BrowserDefaultEngine
    private weak var keyRouter: KeyRouter?
    private let paneFocus: @MainActor (PageWebView) -> Bool
    private let firstPage = CEFFirstPageProbe() // the first page's own load times this launch (startup-tti)
    let healthFeed: (any PageHealthFeed)?

    /// - Parameters:
    ///   - cef: The app's Chromium engine.
    ///   - preference: Reads `browser.defaultEngine` now (the settings snapshot, so pages made while
    ///     windows restore already follow the file).
    ///   - keyRouter: Gets the app's shortcuts from a focused Chromium page.
    ///   - paneFocus: ``focusViewChanged(_:)``: applies the focus model of the pane showing the page again.
    init(cef: CEFEngine, preference: @escaping @MainActor () -> BrowserDefaultEngine, keyRouter: KeyRouter?, healthFeed: (any PageHealthFeed)? = nil, paneFocus: @escaping @MainActor (PageWebView) -> Bool) {
        self.cef = cef
        self.healthFeed = healthFeed
        enginePreference = preference
        self.keyRouter = keyRouter
        self.paneFocus = paneFocus
    }

    func focusViewChanged(_ page: PageWebView) -> Bool { paneFocus(page) }
    /// A page's Inspect Element row: its Chromium DevTools or Web Inspector (WebInspectorTargets).
    func inspectPage(_ view: NSView) { (WebInspectorTargets.target(of: view) ?? nil)?.inspectElement() }
    var preference: BrowserDefaultEngine { enginePreference() }

    var isAvailable: Bool { cef.unavailableReason == nil }

    func serves(_ page: PageDescriptor) -> Bool { CEFPageSchemes.firstParty[page.id] != nil }

    /// Off always reaches the runtime, so a stale "on" is never applied once CEF becomes available.
    func setLivePages(_ live: Bool) -> Bool {
        guard live else { _ = cef.setLivePages(false); return false }
        return isAvailable && cef.setLivePages(true)
    }

    func makePage(_ page: PageDescriptor) async throws -> any PageChromiumPage {
        #if DEBUG || CMUX_BENCH_HOOKS
        // Taken before any suspension: set by the traced chat's own page in this turn (``ChatOpenTrace``).
        let traced = ChatOpenTrace.shared.takeMakingTracedPage()
        #endif
        // Its own pane id: a page is never a tab of a browser pane's Chromium window.
        let configuration = BrowserTabConfiguration(profile: cef.cmuxPageProfile(), pane: BrowserPaneID(rawValue: "cmux-page-" + UUID().uuidString))
        #if DEBUG || CMUX_BENCH_HOOKS
        if traced, ChatOpenTrace.shared.chromiumPane == nil { ChatOpenTrace.shared.chromiumPane = configuration.pane?.rawValue }
        #endif
        DebugTimings.markLaunch("chromium_page.make_start")
        let made = try await cef.makeTab(configuration)
        guard let tab = made as? CEFTab else { made.close(); throw Failure.notChromium }
        (tab.pageThemeSurface, tab.pageSeeThrough, tab.keyRouter) = (.internalPage, true, keyRouter)
        tab.onReadyForKeys = { [weak keyRouter] in keyRouter?.creationInputCoordinator.pageArrived(nil) } // its grant ends a key hold that waited for it
        // The first page's load times (startup-tti), asked once its own document loaded and painted: a page made with no
        // URL is ready for keys on its empty document, which has no DOMContentLoaded or contentful paint to report.
        tab.onRealDocumentLoaded = { [weak tab, firstPage] in if let tab { firstPage.ask(tab, script: LaunchFirstPage.script) { for mark in LaunchFirstPage.marks($0) { DebugTimings.markLaunch(mark.name, at: mark.at) } } } }
        let chromiumPage = CEFPageChromiumPage(tab: tab, pageID: page.id)
        tab.delegate = chromiumPage
        tab.agentRelay.createBrowser()
        guard await tab.agentRelay.browserCreated() else { tab.close(); throw Failure.browserNotCreated }
        let createdAt = Date()
        DebugTimings.markLaunch("chromium_page.browser_created", at: createdAt)
        let adoptedAt = tab.pageSpareAdoptedAt
        let origin = adoptedAt == nil ? "created" : "adopted"
        DebugTimings.markLaunch("chromium_page.browser_origin.\(origin).\(page.id)", at: adoptedAt ?? createdAt)
        for mark in cef.launchMarks(now: DebugTimings.millisecondsSinceProcessStart() / 1_000) { DebugTimings.markLaunch(mark.name, at: Date(timeIntervalSinceNow: mark.offset)) }
        return chromiumPage
    }
}
