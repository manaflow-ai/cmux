import AppKit
import CmuxNextCompat
public import Foundation
public import WebKit
public import CmuxNextDesign

/// The WebKit engine: one `WKWebView` per tab, one persistent
/// `WKWebsiteDataStore` per profile.
public final class WebKitEngine: BrowserEngine {
    public let kind: BrowserEngineKind = .webkit
    public let availability: BrowserEngineAvailability = .available
    public let capabilities: BrowserCapabilities = [
        .devTools, .downloads, .paneFullscreen, .snapshots, .findMatchCount,
    ]

    public let profileStore: WebKitProfileStore
    /// The App's browser stores, shared with the Chromium engine (``BrowserSharedStores``).
    public let stores: BrowserSharedStores
    public let faviconLoader: any BrowserFaviconLoading
    /// Where downloads go. Read when each download starts.
    public var downloadsDirectory: URL
    /// Hosts whose untrusted certificate the user chose to proceed past, per
    /// browser profile, until the app quits (never written to disk).
    var certificateExceptions: [BrowserProfileID: Set<String>] = [:]
    /// Hosts whose warnings were turned on again, per profile, until a page
    /// of theirs verifies (WebKitEngine+CertificateWarnings.swift).
    var certificateRechecks: [BrowserProfileID: Set<String>] = [:]
    /// Checks a rechecked host's certificate before its page loads (tests
    /// replace it).
    var certificateProbe: @Sendable (URL) async -> CertificateProbeResult = { await CertificateProbeResult.probe($0) }
    /// The newest main-frame load per tab held for that check; only it may
    /// show the interstitial.
    var certificateAdmissions: [BrowserTabID: Int] = [:]
    /// Low Power Mode keeps every open and new tab near 60 fps.
    public let lowPowerMode: LowPowerMode
    private var lowPowerModeObservation: LowPowerModeObservation?
    /// Open tabs, which follow Low Power Mode and Safe Browsing setting changes.
    let openTabs = NSHashTable<WebKitTab>.weakObjects()
    /// The default profile's next new tab, made at an idle moment (``WebKitSpareTab``).
    public let spareTab: WebKitSpareTab
    /// The highest rate of a window's display (tests replace it).
    var displayFramesPerSecond: (NSWindow) -> Int = { $0.screen?.maximumFramesPerSecond ?? 60 }
    /// Re-showing a live page after a rate change: nil snapshot takes
    /// WebKit's; the clock times its steps (tests replace both).
    var rateReshowSnapshot: (() async -> NSImage?)?
    var rateReshowClock: any Clock<Duration> = ContinuousClock()
    /// The remembered-sign-in rules for a profile's tabs.
    func httpSignInMemory(for profile: BrowserProfileID) -> BrowserHTTPSignInMemory {
        BrowserHTTPSignInMemory(store: stores.httpCredentials, offTheRecord: profileStore.isOffTheRecord(profile))
    }

    /// Per-profile site permissions, shared with the Chromium engine.
    public var siteSettings: SiteSettingsRegistry { stores.siteSettings }
    /// Browser passkey authorization (one per app; tests inject a fake).
    public var passkeyAuthorization: WebKitPasskeyAuthorization = .shared
    /// Appended to WebKit's user agent, e.g. "cmux/1.0 Safari/605.1.15".
    public var applicationNameForUserAgent: String?
    /// What modified link clicks do (cmux.json `browser.links.*`). Read on
    /// each click.
    public var linkClicks: BrowserLinkClickMapping = .chrome
    /// The organization's URL blocklist and allowlist (Chrome's `URLBlocklist`
    /// and `URLAllowlist` policies); the App sets it from the managed policy.
    public var urlFilter: BrowserURLFilter = .none
    /// Safe Browsing service injected by the App (CMUX-2524/2530).
    public var safeBrowsing: SafeBrowsingService?
    /// HTTPS-First mode (`browser.httpsFirst`, CMUX-2526); balanced by default.
    public var httpsFirstMode: BrowserHTTPSFirstMode = .balanced
    /// Hosts allowed over plain HTTP after clicking "Continue to HTTP site", per profile.
    var insecureHTTPExceptions: [BrowserProfileID: Set<String>] = [:]
    /// Pending HTTPS-First upgraded navigations, by tab id (`WebKitEngine+HTTPSFirst`).
    var pendingHTTPSUpgrades: [BrowserTabID: (upgraded: URL, originalHTTP: URL)] = [:]
    /// ClickFix clipboard warning observer for WebKit tabs (CMUX-2524).
    let clickFixObserver = ClickFixClipboardObserver()
    /// Retains the engine-lifetime preference observation owner (`BrowserLinkClickPreference`).
    public var preferenceObserver: AnyObject?
    /// Answers every tab's `<input type="file">` (the tab's `runOpenPanelWith`): the App's one
    /// made-ahead panel (`AppServices.openPanel`, passed through `TabContentCache`), which agent
    /// composer pages share, so a browser tab's file input gets the panel made ahead when one is,
    /// and its dead-panel guard.
    public let fileInput: any WebFileInputAnswering

    /// An engine over the App's `stores`.
    ///
    /// - Parameters:
    ///   - fileInput: Answers every tab's file input (the App's made-ahead panel; a test passes a stand-in,
    ///     since a test host cannot make an `NSOpenPanel`).
    ///   - stores: The stores both engines share; the App passes its one set, a test ``BrowserSharedStores/inMemory()``.
    ///   - profileStore: The profiles' website data stores; nil builds one over `stores.offTheRecord`.
    ///   - spareTab: The next new tab made ahead (a test passes one on its own clock).
    public init(
        fileInput: any WebFileInputAnswering,
        stores: BrowserSharedStores,
        profileStore: WebKitProfileStore? = nil,
        faviconLoader: any BrowserFaviconLoading = BrowserFaviconLoader.shared,
        downloadsDirectory: URL = DownloadDestination.defaultDirectory,
        applicationNameForUserAgent: String? = "Version/26.0 Safari/605.1.15",
        lowPowerMode: LowPowerMode = .system,
        spareTab: WebKitSpareTab = WebKitSpareTab()
    ) {
        self.spareTab = spareTab
        self.fileInput = fileInput
        self.stores = stores
        self.profileStore = profileStore ?? WebKitProfileStore(offTheRecord: stores.offTheRecord)
        self.faviconLoader = faviconLoader
        self.downloadsDirectory = downloadsDirectory
        self.applicationNameForUserAgent = applicationNameForUserAgent
        self.lowPowerMode = lowPowerMode
        lowPowerModeObservation = lowPowerMode.observe { [weak self] enabled in
            self?.applyRenderRate(lowPowerMode: enabled)
        }
        spareTab.make = { [weak self] in self?.makeSpare() }
    }

    public func makeTab(_ configuration: BrowserTabConfiguration) async throws -> any BrowserTab {
        try makeWebKitTab(configuration)
    }

    /// Synchronous tab creation. Refuses a configuration with a machine
    /// store (a proxied tab): WebKit cannot send loopback requests to a
    /// per-store proxy (remote-localhost.md section 7), so it would load
    /// this Mac's localhost.
    public func makeWebKitTab(_ configuration: BrowserTabConfiguration) throws(BrowserEngineError) -> WebKitTab {
        guard configuration.machineStore == nil else { throw .machineStoreRequiresChromium }
        return makeTab(unproxied: configuration, webViewConfiguration: nil)
    }

    /// A tab that cannot carry a machine store. `webViewConfiguration` is set
    /// only for page-opened windows, where WebKit hands over the
    /// configuration that links the new page to its opener.
    ///
    /// - Parameter loadsAfter: Runs the first load of `initialURL` later. The app passes its after-frame commit for
    ///   a tab a key just made: the first `load` of a new `WKWebView` holds the main thread 15-23 ms, and it came
    ///   before the tab's chrome and its omnibar's focus (`webkit_new`, fleet). nil loads at once. A navigation that
    ///   started first (the person's own address) wins: the later load is skipped.
    public func makeWebKitTab(id: BrowserTabID = .random(), profile: BrowserProfileID = .default, initialURL: URL? = nil,
                              zoom: Double = 1, webViewConfiguration: WKWebViewConfiguration? = nil,
                              loadsAfter: ((@escaping @MainActor () -> Void) -> Void)? = nil) -> WebKitTab {
        makeTab(unproxied: BrowserTabConfiguration(id: id, profile: profile, initialURL: initialURL, zoom: zoom),
                webViewConfiguration: webViewConfiguration, loadsAfter: loadsAfter)
    }

    private func makeTab(unproxied configuration: BrowserTabConfiguration, webViewConfiguration: WKWebViewConfiguration?,
                         loadsAfter: ((@escaping @MainActor () -> Void) -> Void)? = nil) -> WebKitTab {
        let tab: WebKitTab
        // A page-opened window's view must be made from WebKit's configuration, which links it to its opener.
        if webViewConfiguration == nil, configuration.profile == .default, let spare = spareTab.take() {
            spare.adoptSpare(id: configuration.id, zoom: configuration.zoom)
            // Low Power Mode and Safe Browsing may have changed while it waited (it was in no open-tab list).
            applyRenderRate(fullRate: WebKitRenderRate.prefersFullRate(lowPowerMode: lowPowerMode.isEnabled), to: spare)
            // WebKit's built-in warning calls SafariSafeBrowsingLibrary synchronously on
            // the AppKit main thread. SafeBrowsingService performs the custom check
            // asynchronously before navigation instead.
            spare.webView.configuration.preferences.isFraudulentWebsiteWarningEnabled = false
            tab = spare
        } else {
            if webViewConfiguration == nil { spareTab.noteLikely() }
            let webConfiguration = webViewConfiguration ?? makeConfiguration(for: configuration.profile)
            prepare(webConfiguration)
            tab = WebKitTab(configuration: configuration, webViewConfiguration: webConfiguration, engine: self,
                            openedByPage: webViewConfiguration != nil)
        }
        openTabs.add(tab)
        if let url = configuration.initialURL {
            if let loadsAfter {
                loadsAfter { [weak tab] in
                    guard let tab, tab.webView.url == nil, !tab.webView.isLoading else { return } // the person's navigation started first
                    tab.load(url)
                }
            } else {
                tab.load(url)
            }
        }
        return tab
    }

    /// The spare: the default profile's ordinary new tab with an id no tab has, no page, in no
    /// open-tab list until a new tab takes it (it follows a Low Power Mode change from then on).
    private func makeSpare() -> WebKitTab {
        let configuration = makeConfiguration(for: .default)
        prepare(configuration)
        return WebKitTab(configuration: BrowserTabConfiguration(id: .random(), profile: .default),
                         webViewConfiguration: configuration, engine: self)
    }

    /// Every open tab takes the rate for the new Low Power Mode state.
    private func applyRenderRate(lowPowerMode: Bool) {
        for tab in openTabs.allObjects {
            applyRenderRate(fullRate: WebKitRenderRate.prefersFullRate(lowPowerMode: lowPowerMode), to: tab)
        }
    }

    /// Sets `tab` to the display's full rate or near 60 fps. WebKit reads the
    /// rate only when the page's visibility changes, so a page on screen is
    /// re-shown under a snapshot when its rate changes there; a page off
    /// screen takes the rate when it is next shown.
    private func applyRenderRate(fullRate: Bool, to tab: WebKitTab) {
        let webView = tab.webView, preferences = webView.configuration.preferences
        // A WebKit without the feature has no rate to change.
        guard !tab.isClosed, let near60 = preferences.isWebKitFeatureEnabled(WebKitRenderRate.near60FPSFeature),
              near60 == fullRate, WebKitRenderRate.apply(fullRate: fullRate, to: preferences),
              let window = webView.window, !webView.isHiddenOrHasHiddenAncestor else { return }
        // A display at 60 Hz or less renders the same either way: no re-show.
        let display = displayFramesPerSecond(window)
        guard WebKitRenderRate.framesPerSecond(lowPowerMode: !fullRate, displayMaxFPS: display)
                != WebKitRenderRate.framesPerSecond(lowPowerMode: fullRate, displayMaxFPS: display) else { return }
        let snapshot = rateReshowSnapshot ?? { [weak webView] in try? await webView?.takeSnapshot(configuration: nil) }
        tab.rateReshow = WebKitRenderRate.reshow(webView, replacing: tab.rateReshow, snapshot: snapshot, clock: rateReshowClock)
    }

    private func makeConfiguration(for profile: BrowserProfileID) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = profileStore.dataStore(for: profile)
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // WebKit's built-in warning calls SafariSafeBrowsingLibrary synchronously on
        // the AppKit main thread. SafeBrowsingService performs the custom check
        // asynchronously before navigation instead.
        configuration.preferences.isFraudulentWebsiteWarningEnabled = false
        configuration.upgradeKnownHostsToHTTPS = httpsFirstMode != .off
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.allowsAirPlayForMediaPlayback = true
        configuration.applicationNameForUserAgent = applicationNameForUserAgent
        return configuration
    }

    /// Settings every tab needs, including page-opened ones.
    private func prepare(_ configuration: WKWebViewConfiguration) {
        // The display's full rate (120 Hz on ProMotion); near 60 fps in Low
        // Power Mode. Open tabs follow a later change (applyRenderRate).
        WebKitRenderRate.apply(fullRate: WebKitRenderRate.prefersFullRate(lowPowerMode: lowPowerMode.isEnabled),
                               to: configuration.preferences)
        // Native element fullscreen takes over the display; the pane shim
        // replaces it (PaneFullscreenScript).
        configuration.preferences.isElementFullscreenEnabled = false
        // Private preference: enables "Inspect Element" in the context menu.
        CheckedKVC.set("developerExtrasEnabled", to: true, on: configuration.preferences)
        // Private preference: a page's video may enter picture-in-picture
        // (`requestPictureInPicture`, the controls' button); off, WebKit
        // refuses it with NotSupportedError. Absent on older WebKit: skipped.
        CheckedKVC.set("allowsPictureInPictureMediaPlayback", to: true, on: configuration.preferences)
        // Every tab gets its own controller. A page-opened configuration is a
        // copy of the opener's and would otherwise share its message handlers.
        configuration.userContentController = WKUserContentController()
    }
}
