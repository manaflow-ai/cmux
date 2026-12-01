import CmuxNextBrowser
import Foundation
import CmuxNextAccounts

/// Reads whether the cmux browser profile a new tab would use is signed in to
/// Stripe Link (``StripeLinkCookieRule``). Chromium: a private copy of the
/// profile's `Cookies` database, columns `host_key`, `has_expires` and
/// `expires_utc` only (never a value). WebKit: the profile's cookie store,
/// for the built-in profile or one the profile book holds.
@MainActor
struct BrowserProfileLinkSession {
    let services: AppServices

    /// The wire id of the profile a new tab of the focused pane gets
    /// (the same one `LinkRouter.open(_:in: .cmuxBrowser)` uses).
    func profileForNewTab(source: String? = nil) -> String {
        guard let controller = services.linkOpener.source(tab: source) else { return BrowserProfileRecord.defaultID }
        return services.browserProfiles.profileForNewTab(in: controller.pane.handle, on: services.machines.daemon(forPane: controller.pane),
                                                         explicit: nil)
    }

    /// LinkRouter's `prepareCmuxPage`: a page of cmux's own site gets the app's session in its tab's profile (``SignedInWebPage``), then opens.
    func openSignedIn(_ url: URL, source: String?, open: @escaping () -> Void) {
        let page = SignedInWebPage.live(auth: services.cloud.auth, write: { [cef = services.cache.cef] in _ = try await cef.importCookies($0, into: $1) })
        guard page.mayHandOff(url) else { return open() }
        let profile = services.browserProfiles.book.engineProfile(for: profileForNewTab(source: source))
        Task { _ = await page.prepare(url, profile: profile); open() } // task-owner: one handoff before the page opens; the CLI bounds each call
    }

    /// Whether profile `wireID` holds a Link session cookie at `now`.
    func hasSession(profile wireID: String, now: Date = Date()) async -> Bool {
        let rule = StripeLinkCookieRule()
        let book = services.browserProfiles.book
        let engine = book.engineProfile(for: wireID)
        let file = CEFProfileStorage.forApplication(bundleIdentifier: Bundle.main.bundleIdentifier)
            .cachePath(for: engine).appending(path: "Cookies")
        let chromium = await Task.detached(priority: .userInitiated) { Self.chromiumCookies(file) }.value
        if rule.hasSession(chromium, now: now) { return true }
        let store = services.cache.webKit.profileStore
        guard !store.isOffTheRecord(engine),
              engine == .default || book.profiles.contains(where: { book.engineProfile(for: $0.id) == engine }) else { return false }
        let cookies = await store.dataStore(for: engine).httpCookieStore.allCookies()
        return rule.hasSession(cookies.map { ($0.domain, $0.expiresDate) }, now: now)
    }

    /// Domain and expiry of every cookie in a Chromium `Cookies` database;
    /// empty when the file is missing or unreadable.
    nonisolated static func chromiumCookies(_ file: URL) -> [(String, Date?)] { ChromiumCookieRows.read(file).map { ($0.host, $0.expires) } }
}
