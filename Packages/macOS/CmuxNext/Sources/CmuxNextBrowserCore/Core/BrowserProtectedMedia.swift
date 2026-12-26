import Foundation

/// Protected (DRM) media a Chromium page could not play, and whether its tab reopens in WebKit.
///
/// cmux's Chromium loads the Widevine CDM but has no VMP signature, so a licence server that
/// enforces VMP refuses its key: Spotify plays a track's clear lead (10 to 20 s), stalls waiting for
/// the key, and skips; Netflix, Disney+, Tidal and the like fail the same way. Where the CDM is
/// missing, `navigator.requestMediaKeySystemAccess("com.widevine.alpha", ...)` is refused outright.
/// WebKit plays them with FairPlay. ``probeScript`` watches the page's EME calls and reports the
/// first failure (``reason``); the host moves the tab to WebKit (`BrowserDRMFallback`).
public nonisolated struct BrowserProtectedMedia: Sendable, Hashable {
    /// The key system the page asked for (`com.widevine.alpha`).
    public let keySystem: String
    /// How it failed: ``refused`` (no key system access), or a licence failure: `update-rejected`
    /// (the CDM refused the licence), `key-status-internal-error` or `key-status-output-restricted`
    /// (no usable key), `license-http-403` (the licence request's HTTP status), `license-network`
    /// or `waiting-for-key` (a player waited for a key that never came).
    public let reason: String

    /// A refusal of the key system itself.
    public static let refused = "refused"

    /// - Parameters:
    ///   - keySystem: The key system the page asked for.
    ///   - reason: How it failed (``refused`` by default).
    public init(keySystem: String, reason: String = BrowserProtectedMedia.refused) {
        self.keySystem = keySystem
        self.reason = reason
    }

    /// Whether the key system was granted and its licence failed (the VMP case), not refused.
    public var isLicenceFailure: Bool { reason != Self.refused }

    /// Whether this is a protected key system cmux's Chromium cannot serve: Widevine, PlayReady or
    /// FairPlay. Clear Key (`org.w3.clearkey`) is not: Chromium has it, and a refusal there is the
    /// page's own configuration.
    public var needsAnotherEngine: Bool {
        let name = keySystem.lowercased()
        return ["com.widevine.alpha", "com.microsoft.playready", "com.apple.fps"].contains { name == $0 || name.hasPrefix($0 + ".") }
    }

    /// Whether the tab reopens in WebKit at the same address.
    ///
    /// - Parameters:
    ///   - engineIsChromium: The tab is a Chromium tab (a WebKit tab never reopens).
    ///   - enginePinned: Someone asked for this tab's engine (`--engine chromium`, a site rule for
    ///     Chromium): their choice wins.
    ///   - alreadyReopened: The tab reopened once already.
    /// - Returns: True to reopen it in WebKit.
    public func reopensInWebKit(engineIsChromium: Bool, enginePinned: Bool, alreadyReopened: Bool) -> Bool {
        engineIsChromium && needsAnotherEngine && !enginePinned && !alreadyReopened
    }

}

extension BrowserProtectedMedia {
    /// The note a tab shows once it moved to WebKit for its protected media.
    /// Localized copy (`text`, `settingsTitle`) lives in `CmuxNextBrowser`.
    public nonisolated enum Notice: Equatable, Sendable {
        /// A site rule or an unlearned failure moved the tab.
        case reopened
        /// The failure's host was added to `browser.learnedWebKitSites`.
        case learned
    }
}
