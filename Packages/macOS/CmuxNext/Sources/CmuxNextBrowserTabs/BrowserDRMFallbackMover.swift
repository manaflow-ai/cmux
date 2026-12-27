public import CmuxNextBrowserCore
import CmuxNextDaemon
public import CmuxNextSettings
public import Foundation
public import WebKit
import os

private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "browser.drm")

/// What ``BrowserDRMFallbackMover`` needs from the app, by tab id (`AppServices+BrowserDRMFallbackHost.swift`).
@MainActor
public protocol BrowserDRMFallbackHost: AnyObject {
    /// The id of the tab that shows `page`, nil while it has none (a page with no tab record yet).
    func drmTabKey(of page: any BrowserTab) -> String?
    /// The tab's pane shows it now.
    func drmShown(_ key: String) -> Bool
    /// Someone asked for the tab's engine (`--engine chromium`, the other-browser modifier).
    func drmEnginePinned(_ key: String) -> Bool
    /// The tab moved to WebKit once already.
    func drmMoved(_ key: String) -> Bool
    /// Marks the tab moved.
    func drmNoteMoved(_ key: String)
    /// An incognito tab, or an off-the-record profile: nothing is written down.
    func drmOffTheRecord(_ key: String, profile: BrowserProfileID) -> Bool
    /// The tab's daemon can move its engine in place (local, `frontend-browser-tab-engine-v1`).
    func drmMovesInPlace(_ key: String) -> Bool
    /// Moves the tab record to WebKit; false when the daemon refused.
    func drmMoveRecord(_ key: String) async -> Bool
    /// The live site rules (`browser.siteEngines` with the learned sites).
    var drmRules: BrowserSiteEngines { get }
    /// Adds a host to `browser.learnedWebKitSites`.
    func drmLearn(_ host: String) async throws
    /// The WebKit cookie store of a profile.
    func drmCookieStore(_ profile: BrowserProfileID) -> WKHTTPCookieStore?
    /// A WebKit page for the tab.
    func drmWebKitPage(id: BrowserTabID, profile: BrowserProfileID, url: URL, zoom: Double) -> any BrowserTab
    /// Whether `page` is still the tab's page.
    func drmShows(_ page: any BrowserTab, in key: String) -> Bool
    /// Replaces the tab's page.
    func drmSwap(_ key: String, to page: any BrowserTab)
    /// Shows a note on the tab's page (the learned note with its Settings button).
    func drmNotice(_ notice: CmuxNextBrowserCore.BrowserProtectedMedia.Notice, in key: String)
    /// Opens the address in a WebKit tab after the tab (behind it when `background`) with the note, and closes the tab.
    func drmReopen(_ key: String, url: URL, background: Bool, notice: CmuxNextBrowserCore.BrowserProtectedMedia.Notice)
}

/// Moves a Chromium tab whose protected (DRM) media cannot play to WebKit (``BrowserDRMFailureMove``),
/// and the tabs the site rules move (``BrowserSiteEngineFollower``). This owns the order:
///
/// 1. the tab is marked moved (once its in-place move is sure to happen), so it never moves twice;
/// 2. in place (``BrowserDRMFallback/swapsInPlace`` and a daemon that can change a tab's engine): the
///    cookies the page's host is sent are copied into the WebKit profile's store, the daemon moves the
///    tab record to WebKit, and only then the page is swapped (same tab id, place and focus) and shows
///    the note. A refused record move falls back to a new WebKit tab after it;
/// 3. otherwise: a new WebKit tab right after it, and the Chromium tab closes.
///
/// With the `learned` fallback a failure's host is added to `browser.learnedWebKitSites`.
@MainActor
public final class BrowserDRMFallbackMover {
    private let mode: @MainActor () -> BrowserDRMFallback
    private let host: @MainActor () -> (any BrowserDRMFallbackHost)?
    /// The last learning write: each waits for the one before, so two tabs that fail at once both land
    /// in `browser.learnedWebKitSites` (each write reads the list and writes it back).
    private var learning: Task<Void, Never>?
    /// Tabs whose in-place move is under way (marked moved only once it is sure to happen).
    private var moving: Set<String> = []

    /// - Parameters:
    ///   - mode: The live fallback mode (the `browser.drmFallback` variant), read at each decision.
    ///   - host: The app, nil once it is gone.
    public init(mode: @escaping @MainActor () -> BrowserDRMFallback, host: @escaping @MainActor () -> (any BrowserDRMFallbackHost)?) {
        self.mode = mode
        self.host = host
    }

    /// The follower that moves a Chromium tab for its site's `browser.siteEngines` rule (a stand-in's page is
    /// checked again once it has its tab).
    public func siteFollower() -> BrowserSiteEngineFollower {
        BrowserSiteEngineFollower(rules: { [weak self] in self?.host()?.drmRules ?? .fallback }, mode: mode, tab: { [weak self] page in
            guard let host = self?.host(), let key = host.drmTabKey(of: page), !key.hasPrefix(ProvisionalTab.idPrefix) else { return nil }
            return .init(enginePinned: host.drmEnginePinned(key), alreadyReopened: host.drmMoved(key), shown: host.drmShown(key))
        }, reopen: { [weak self] page, url, background in self?.move(page, to: url, background: background, notice: .reopened) })
    }

    /// `page` reported protected media it could not play.
    ///
    /// - Returns: The move it made and its work (the learning, then an in-place move), for logs and
    ///   tests; nil when the page has no tab.
    @discardableResult
    public func failed(_ page: any BrowserTab, _ media: BrowserProtectedMedia) -> (move: BrowserDRMFailureMove, work: Task<Void, Never>)? {
        guard let host = host(), let key = host.drmTabKey(of: page), !key.hasPrefix(ProvisionalTab.idPrefix) else { return nil }
        let url = page.state.url
        let mode = mode()
        let move = BrowserDRMFailureMove(media: media, mode: mode, engineIsChromium: page.engineKind == .cef, enginePinned: host.drmEnginePinned(key),
                                         alreadyReopened: host.drmMoved(key), agentDriven: page.isAgentDriven,
                                         movesInPlace: mode.swapsInPlace && host.drmMovesInPlace(key),
                                         offTheRecord: host.drmOffTheRecord(key, profile: page.profileID), siteEngine: host.drmRules.engine(for: url), url: url)
        logger.notice("protected media failed (\(media.reason, privacy: .public)): moves \(move.swaps), learns \(move.learnedHost != nil)")
        let moving = move.swaps ? url.flatMap {
            self.move(page, to: $0, background: false, notice: move.learnedHost == nil ? .reopened : .learned)
        } : nil
        let before = learning
        // task-owner: the learning write (after the one before it) and the in-place move it waits for (tests and logs read it).
        let work = Task { [weak host] in
            if let learned = move.learnedHost {
                await before?.value
                if let host {
                    do { try await host.drmLearn(learned) } catch { logger.error("learning a WebKit site failed: \(String(describing: error), privacy: .public)") }
                }
            }
            await moving?.value
        }
        if move.learnedHost != nil { learning = work }
        return (move, work)
    }

    /// Moves `page`'s tab to WebKit at `url`, once.
    ///
    /// - Returns: The task of an in-place move, nil for a new tab or nothing.
    @discardableResult
    public func move(_ page: any BrowserTab, to url: URL, background: Bool, notice: CmuxNextBrowserCore.BrowserProtectedMedia.Notice) -> Task<Void, Never>? {
        guard let host = host(), let key = host.drmTabKey(of: page), !host.drmMoved(key), !moving.contains(key) else { return nil }
        guard mode().swapsInPlace, host.drmMovesInPlace(key) else {
            host.drmReopen(key, url: url, background: background, notice: notice)
            return nil
        }
        moving.insert(key)
        // task-owner: one in-place move; cookies, then the record, then the page.
        return Task { [weak self, weak host, weak page] in
            defer { self?.moving.remove(key) }
            guard let host, let page else { return }
            if let store = host.drmCookieStore(page.profileID) { await BrowserEngineSwapCookies.carry(from: page, to: url, into: store) }
            // Closed or re-made while the cookies were copied: the record stays as it is, and the tab may move later.
            guard host.drmShows(page, in: key) else { return }
            host.drmNoteMoved(key)
            guard await host.drmMoveRecord(key) else {
                logger.error("in-place engine move refused; opening a WebKit tab")
                return host.drmReopen(key, url: url, background: background, notice: notice)
            }
            // Closed during the record move: nothing to swap. A page re-made in that one round trip is made from
            // the record, which says WebKit by then.
            guard host.drmShows(page, in: key) else { return }
            host.drmSwap(key, to: host.drmWebKitPage(id: page.id, profile: page.profileID, url: page.state.url ?? url, zoom: page.state.zoom))
            host.drmNotice(notice, in: key)
        }
    }
}
