import CmuxNextBrowser
import CmuxNextBrowserTabs
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextSettings
import Foundation
import WebKit

extension AppServices: BrowserDRMFallbackHost {
    func drmTabKey(of page: any BrowserTab) -> String? { cache.key(of: page).flatMap(cache.tabModel)?.id }
    func drmShown(_ key: String) -> Bool { cache.existingBrowser(key)?.state.chrome != nil }
    func drmEnginePinned(_ key: String) -> Bool { cache.tabModel(key).map(cache.browserTabs.isEnginePinned) ?? true }
    /// Another Mac's tab counts as moved: the move there would close that Mac's tab, which nobody asked for.
    func drmMoved(_ key: String) -> Bool { cache.tabModel(key).map { cache.browserTabs.reopenedForProtectedMedia($0) || !machines.daemon(forTab: $0).takesAutomaticChanges } ?? true }
    func drmNoteMoved(_ key: String) { _ = cache.tabModel(key).map(cache.browserTabs.noteProtectedMediaReopen) }
    func drmOffTheRecord(_ key: String, profile: BrowserProfileID) -> Bool { cache.browserTabs.isIncognitoTab(key) || browserStores.offTheRecord.isOffTheRecord(profile) }
    func drmMovesInPlace(_ key: String) -> Bool { cache.tabModel(key).map(machines.daemon(forTab:))?.movesBrowserEnginesInPlace ?? false }
    func drmMoveRecord(_ key: String) async -> Bool { await cache.tabModel(key).map(machines.daemon(forTab:))?.moveBrowserTab(cache.tabModel(key), to: .webkit) ?? false }
    var drmRules: BrowserSiteEngines { cache.browserTabs.preference.siteEngines }
    func drmLearn(_ host: String) async throws { _ = try await settings?.addLearnedWebKitSite(host: host) }
    func drmCookieStore(_ profile: BrowserProfileID) -> WKHTTPCookieStore? { cache.webKit.profileStore.dataStore(for: profile).httpCookieStore }
    func drmWebKitPage(id: BrowserTabID, profile: BrowserProfileID, url: URL, zoom: Double) -> any BrowserTab { cache.webKit.makeWebKitTab(id: id, profile: profile, initialURL: url, zoom: zoom) }
    func drmShows(_ page: any BrowserTab, in key: String) -> Bool { cache.existingBrowser(key)?.tab === page }
    func drmSwap(_ key: String, to page: any BrowserTab) { cache.swapPage(key, with: page) }
    func drmNotice(_ notice: BrowserProtectedMedia.Notice, in key: String) { cache.existingBrowser(key)?.state.showNotice(notice.text, action: notice.settingsTitle.map { title -> (title: String, run: () -> Void) in (title: title, run: { [weak self] () -> Void in _ = try? self?.settingsWindow.show(section: nil, setting: BrowserSiteEngines.learnedPath.joined(separator: ".")) }) }) } // the learned note's button: Settings at the learned sites row
    func drmReopen(_ key: String, url: URL, background: Bool, notice: BrowserProtectedMedia.Notice) { cache.pageRequests.reopenInWebKit(key, url: url, background: background, notice: notice.text) }
}
