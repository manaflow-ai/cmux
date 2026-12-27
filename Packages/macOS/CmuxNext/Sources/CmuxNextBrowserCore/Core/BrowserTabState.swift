public import CmuxNextCompat
public import Foundation

/// Where the current page load is.
public nonisolated enum BrowserLoadPhase: Hashable, Sendable {
    /// Nothing loaded yet.
    case idle
    /// A navigation started; the old page is still on screen.
    case provisional
    /// The new document replaced the old one and is still loading.
    case committed
    /// The last navigation finished or was stopped after it committed.
    case finished
    /// The last navigation failed.
    case failed(BrowserLoadError)

    /// The load ended: finished, stopped after it committed, or failed.
    public var hasEnded: Bool {
        switch self {
        case .finished, .failed: true
        case .idle, .provisional, .committed: false
        }
    }
}

/// Transport security of the committed page, as shown by the address bar
/// and the page info bubble (Chromium `security_state::SecurityLevel`).
public nonisolated enum BrowserSecurityState: Hashable, Sendable {
    case none
    /// HTTPS with a valid certificate and no insecure subresources.
    case secure
    /// Plain HTTP.
    case insecure
    /// HTTPS that loaded insecure subresources ("not fully secure").
    case mixedContent
    /// HTTPS with a certificate error (Chromium `DANGEROUS` for a bad cert).
    case broken
    /// A site the engine flagged as malware or phishing.
    case dangerous
    case local
}

/// Everything the chrome needs to render a tab. One value type shared by all
/// engines; engines produce it through `BrowserTabStateMachine`.
public nonisolated struct BrowserTabState: Hashable, Sendable {
    public var url: URL?
    public var title: String?
    public var faviconURL: URL?
    public var phase: BrowserLoadPhase
    /// Load progress in `0...1`. Meaningful only while `isLoading`.
    public var progress: Double
    public var canGoBack: Bool
    public var canGoForward: Bool
    /// The session history around the current entry: back URLs oldest
    /// first, forward URLs nearest first. Nil when the engine does not
    /// report them.
    public var backURLs: [String]?
    public var forwardURLs: [String]?
    /// Page zoom factor, 1.0 = 100 %.
    public var zoom: Double
    /// True while page content is "fullscreen" inside the pane.
    public var isContentFullscreen: Bool
    public var security: BrowserSecurityState
    /// The navigation whose callbacks are currently accepted.
    public var activeNavigation: BrowserNavigationID?
    /// Set when the page's content process ended (the "sad tab"). Cleared
    /// when a navigation starts (Reload).
    public var processExit: BrowserProcessExit?
    /// The page stopped handling input ("Page unresponsive").
    public var isUnresponsive: Bool
    /// What the page plays (`BrowserMediaState+Scripts`); nil when nothing.
    public var media: BrowserMediaState?
    /// The tab is muted (`BrowserAudioMuting`); kept across navigations.
    public var isAudioMuted = false
    /// A load ended in this tab (finished, stopped or failed): any later load is one the page or
    /// the user started, never the tab's own opening load.
    public var hasEndedLoad = false
    /// Documents this tab committed (each main-frame commit, so each new document a load brought, its client redirects
    /// included), counted from 0 by the tab state machine: a change of it is a new document even when several commits
    /// land between two reads, and a URL change with none (pushState, a fragment, an address echo) keeps the document.
    public var commits = 0
    /// Where the shown page last said its scrolling settled (``BrowserScrollReport``); nil until it scrolls.
    public var scrollReport: BrowserScrollReport?

    public init(
        url: URL? = nil,
        title: String? = nil,
        faviconURL: URL? = nil,
        phase: BrowserLoadPhase = .idle,
        progress: Double = 0,
        canGoBack: Bool = false,
        canGoForward: Bool = false,
        zoom: Double = 1,
        isContentFullscreen: Bool = false,
        security: BrowserSecurityState = .none,
        activeNavigation: BrowserNavigationID? = nil,
        processExit: BrowserProcessExit? = nil,
        isUnresponsive: Bool = false,
        media: BrowserMediaState? = nil
    ) {
        self.url = url
        self.title = title
        self.faviconURL = faviconURL
        self.phase = phase
        self.progress = progress
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.zoom = zoom
        self.isContentFullscreen = isContentFullscreen
        self.security = security
        self.activeNavigation = activeNavigation
        self.processExit = processExit
        self.isUnresponsive = isUnresponsive
        self.media = media
    }

    public var isLoading: Bool {
        switch phase {
        case .provisional, .committed: true
        case .idle, .finished, .failed: false
        }
    }

    /// Whether the toolbar shows this load (Stop, the progress line): a new tab's opening load of
    /// the New Tab page is quiet, like Chromium's, so its chrome is settled on its first frame. A
    /// later load shows even while the address still reads the New Tab page: one the page starts
    /// (a tile, a link) names no address until it commits.
    public var showsLoad: Bool { isLoading && (hasEndedLoad || !BrowserNewTabPage.isNewTabPage(url)) }

    /// The request is out and no response committed yet (Chromium's waiting throbber state).
    /// cmux draws it with the same clockwise spinner as loading.
    public var isWaiting: Bool {
        if case .provisional = phase { return true }
        return false
    }

    public var loadError: BrowserLoadError? {
        if case .failed(let error) = phase { return error }
        return nil
    }
}

extension BrowserTabState {
    /// What a picture of the page shows, as navigation and load events tell it: its URL, title and whether its
    /// load finished. Scrolling or typing in the page does not move it (a cached thumbnail stays current).
    public var pictureVersion: Int {
        var hasher = Hasher()
        hasher.combine(url)
        hasher.combine(title)
        hasher.combine(phase == .finished)
        return hasher.finalize()
    }
}

extension BrowserSecurityState {
    /// Scheme-level security. Engines refine it when they know about mixed content or certificate problems.
    public nonisolated static func security(for url: URL?) -> BrowserSecurityState {
        switch url?.scheme?.lowercased() {
        case "https": .secure
        case "http": .insecure
        case "file", "about", "data", "blob": .local
        default: .none
        }
    }
}
