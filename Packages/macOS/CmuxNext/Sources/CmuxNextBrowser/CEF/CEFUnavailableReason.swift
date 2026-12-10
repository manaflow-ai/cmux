/// Why the Chromium engine cannot open a tab, typed for diagnostics
/// (`debug.cef`) and for the WebKit fallback notice.
public nonisolated enum CEFUnavailableReason: Equatable, Sendable {
    /// The runtime was not embedded in this app bundle (fleet and CI builds
    /// have no CEF artifact) and the build has no runtime pack to download.
    case notBundled
    /// The build downloads Chromium on first use and it is not installed
    /// yet (plans/cmux-next/bundle-size-DESIGN.md section 6). `fraction` is
    /// the download progress from 0 to 1, nil before bytes flow (waiting for
    /// the network, verifying, unpacking).
    case downloading(fraction: Double?)
    /// The last download or install attempt failed; another follows. The
    /// message says why (for diagnostics; the UI shows a summary).
    case downloadFailed(String)
    /// Loading the framework or `CefInitialize` failed; the message says why.
    case startFailed(String)
    /// Another copy of this build holds its Chromium profile: this process is a second copy (`SingleInstanceGuard`'s
    /// `.launchBeside`, ``CEFSecondCopy``). Chromium cannot start in this process until both quit and one reopens.
    case profileInUse
    /// CEF shut down (the app is quitting); it cannot start again.
    case shutDown

    /// Stable code for diagnostics: `notBundled`, `downloading`,
    /// `downloadFailed`, `startFailed`, `profileInUse`, `shutDown`.
    public var code: String {
        switch self {
        case .notBundled: "notBundled"
        case .downloading: "downloading"
        case .downloadFailed: "downloadFailed"
        case .startFailed: "startFailed"
        case .profileInUse: "profileInUse"
        case .shutDown: "shutDown"
        }
    }

    /// The failure message for `startFailed` and `downloadFailed`.
    public var detail: String? {
        switch self {
        case .startFailed(let message), .downloadFailed(let message): message
        case .notBundled, .downloading, .profileInUse, .shutDown: nil
        }
    }

    /// True when a Chromium tab must wait in place instead of loading in WebKit: Chromium failed to start in this
    /// process (`CefInitialize` runs once per process), and WebKit has none of Chromium's cookies, so a signed-in
    /// page would come back signed out (github.com/login?return_to=…, field log 2026-10-26). A build without
    /// Chromium or one still downloading it keeps the WebKit fallback. A profile another copy holds is the same: the
    /// tab's cookies are in that profile.
    public var keepsChromiumTabsOutOfWebKit: Bool {
        switch self {
        case .startFailed, .profileInUse: true
        case .notBundled, .downloading, .downloadFailed, .shutDown: false
        }
    }

    /// The notice of a Chromium tab that waits instead of loading (``keepsChromiumTabsOutOfWebKit``): why, in the
    /// person's words, and what loads it.
    public var waitingNotice: String { self == .profileInUse ? Strings.cefWaitsProfileInUse : Strings.cefWaitsStartFailed }

    /// Why Chromium cannot open a tab while another copy holds the profile (``profileInUse``), also the notice of a new
    /// tab that opened in the other engine instead.
    public static var profileInUseMessage: String { Strings.cefProfileInUse }

    /// True while the runtime is still on its way (downloading or retrying):
    /// a Chromium request should start or hurry the download.
    public var isAwaitingDownload: Bool {
        switch self {
        case .downloading, .downloadFailed: true
        case .notBundled, .startFailed, .profileInUse, .shutDown: false
        }
    }
}
