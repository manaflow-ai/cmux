public import CmuxNextBrowserCore
public import CmuxNextCompat
public import Foundation

/// The browser stores both engines and the App share, constructed once by the App and passed by
/// `init` to each engine: one answer to "is this profile off the record", one site-permission
/// registry and one zoom-per-site table, so a decision made in one engine applies in the other.
///
/// Every store that keeps profile data asks the same ``OffTheRecordProfiles``: a second set would
/// answer "not off the record" for an incognito profile and write its data to disk. So the App
/// builds one ``application(loginKeychain:)`` set, and tests build an ``inMemory()`` set each.
///
/// ```swift
/// let stores = BrowserSharedStores.application(loginKeychain: loginKeychain)
/// let webKit = WebKitEngine(stores: stores)
/// let cef = CEFEngine(source: source, stores: stores, signInCallbacks: CEFSignInCallbacks())
/// ```
@MainActor
public final class BrowserSharedStores {
    /// The incognito profiles: begun and ended by the App, read by every store.
    public let offTheRecord: OffTheRecordProfiles
    /// Per-profile site permissions (``SiteSettingsRegistry``).
    public let siteSettings: SiteSettingsRegistry
    /// Zoom per site and profile (``SiteZoomLevels``).
    public let siteZoom: SiteZoomLevels
    /// Persisted website top chrome colors per site, appearance, and profile (``SiteChromeColors``).
    public let siteChrome: SiteChromeColors
    /// Per-site Dark Page preferences shared by WebKit and Chromium (``DarkPagesStore``).
    public let darkPages: DarkPagesStore
    /// HTTP sign-ins the user chose to remember (the WebKit engine's).
    package let httpCredentials: any BrowserHTTPCredentialStoring
    /// The app's one login keychain guard (``application(loginKeychain:)``); nil in memory-only stores, which never
    /// touch the person's keychain.
    package let loginKeychain: LoginKeychain?
    /// Pages' screen shares in the Screen Sharing helper (the Chromium engine's, ``CEFPageCapture``); in memory-only
    /// stores it has no helper, and pages capture in cmux's process.
    package let pageCapture: CEFPageCapture

    /// Stores over `offTheRecord`.
    ///
    /// - Parameters:
    ///   - offTheRecord: The incognito profiles every store asks.
    ///   - siteSettings: Site permissions built over the same `offTheRecord`.
    ///   - siteZoom: Zoom levels built over the same `offTheRecord`.
    ///   - httpCredentials: Remembered HTTP sign-ins.
    ///   - captureHelper: Finds the helper pages' screen shares run in; nil keeps them in cmux's process.
    package init(offTheRecord: OffTheRecordProfiles, siteSettings: SiteSettingsRegistry, siteZoom: SiteZoomLevels,
                 siteChrome: SiteChromeColors? = nil, darkPages: DarkPagesStore? = nil,
                 httpCredentials: any BrowserHTTPCredentialStoring, loginKeychain: LoginKeychain? = nil,
                 captureHelper: BrowserCaptureHelper.Lookup? = nil) {
        self.loginKeychain = loginKeychain
        pageCapture = CEFPageCapture(helper: captureHelper)
        self.offTheRecord = offTheRecord
        self.siteSettings = siteSettings
        self.siteZoom = siteZoom
        self.siteChrome = siteChrome ?? SiteChromeColors(directory: nil, offTheRecord: offTheRecord)
        self.darkPages = darkPages ?? DarkPagesStore(directory: nil, offTheRecord: offTheRecord)
        self.httpCredentials = httpCredentials
    }

    /// The App's stores: site settings and zoom levels in files under Application Support (one per
    /// profile; an incognito profile keeps its own in memory), HTTP sign-ins in the Keychain behind
    /// the app's one `loginKeychain`, pages' screen shares in the helper `captureHelper` finds.
    public static func application(loginKeychain: LoginKeychain, captureHelper: BrowserCaptureHelper.Lookup? = nil) -> BrowserSharedStores {
        let offTheRecord = OffTheRecordProfiles()
        return BrowserSharedStores(
            offTheRecord: offTheRecord,
            siteSettings: SiteSettingsRegistry(
                persistence: { profile in FileSitePermissionPersistence(fileURL: SiteSettingsRegistry.defaultFile(for: profile)) },
                offTheRecord: offTheRecord),
            siteZoom: SiteZoomLevels(directory: SiteZoomLevels.defaultDirectory(), offTheRecord: offTheRecord),
            siteChrome: SiteChromeColors(directory: SiteChromeColors.defaultDirectory(), offTheRecord: offTheRecord),
            darkPages: DarkPagesStore(directory: DarkPagesStore.defaultDirectory(), offTheRecord: offTheRecord),
            httpCredentials: KeychainHTTPCredentialStore.standard(loginKeychain: loginKeychain), loginKeychain: loginKeychain,
            captureHelper: captureHelper)
    }

    /// Stores that keep everything in memory (tests, a debug window): nothing reaches the person's
    /// files or Keychain.
    public static func inMemory() -> BrowserSharedStores {
        let offTheRecord = OffTheRecordProfiles()
        return BrowserSharedStores(
            offTheRecord: offTheRecord,
            siteSettings: SiteSettingsRegistry(persistence: { _ in MemorySitePermissionPersistence() }, offTheRecord: offTheRecord),
            siteZoom: SiteZoomLevels(directory: nil, offTheRecord: offTheRecord),
            siteChrome: SiteChromeColors(directory: nil, offTheRecord: offTheRecord),
            darkPages: DarkPagesStore(directory: nil, offTheRecord: offTheRecord),
            httpCredentials: ForgettingHTTPCredentialStore())
    }
}
