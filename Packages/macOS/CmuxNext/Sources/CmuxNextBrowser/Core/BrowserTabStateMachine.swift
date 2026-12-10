public import Foundation

/// Input to `BrowserTabStateMachine`. Engines translate their native
/// callbacks (WKNavigationDelegate, KVO, CEF handlers) into these events.
public nonisolated enum BrowserNavigationEvent: Hashable, Sendable {
    case started(BrowserNavigationID, url: URL?)
    /// The address a page will load once its engine has a page for it (a Chromium tab no pane showed yet): the
    /// address shows, and nothing loads or commits until the engine starts the load (`.started`).
    case addressPending(URL)
    /// The engine no longer shows the address a load showed before any document of it committed (Chromium hid a
    /// page-opened tab's pending entry, or its load ended with no commit): the tab shows no address.
    case pendingAddressWithdrawn
    case redirected(BrowserNavigationID, url: URL?)
    case committed(BrowserNavigationID, url: URL?)
    case finished(BrowserNavigationID)
    case failed(BrowserNavigationID, BrowserLoadError)
    /// The user or the engine stopped the active load.
    case stopped
    case progress(Double)
    /// URL change without a navigation (pushState, fragment, KVO echo).
    case urlChanged(URL?)
    case titleChanged(String?)
    case historyChanged(canGoBack: Bool, canGoForward: Bool)
    /// The URLs of the back and forward lists (engines that expose them).
    case historyListed(back: [String], forward: [String])
    case faviconChanged(URL?)
    case zoomChanged(Double)
    case contentFullscreenChanged(Bool)
    case securityChanged(BrowserSecurityState)
    /// The content process ended; the page is gone until the next load.
    case processExited(BrowserProcessExit)
    /// The content process stopped (true) or resumed (false) handling input.
    case unresponsiveChanged(Bool)
    /// One frame's media report (`BrowserMediaState+Scripts`); nil when that frame plays nothing.
    /// `frame` is the id the frame's observer picked for its document: a report replaces only
    /// its own frame's (`BrowserMediaFrames`).
    case mediaChanged(BrowserMediaState?, frame: String = "")
    /// The tab was muted (true) or unmuted (`BrowserAudioMuting`).
    case audioMutedChanged(Bool)
    /// The page's AI chat started or ended an answer (``BrowserChatBusyScript``).
    case chatAnswerChanged(BrowserChatAnswer)
    /// The shown page's scrolling settled at `y` CSS pixels (``BrowserScrollReportScript``).
    case pageScrolled(Double)
}

/// Pure reducer from engine events to `BrowserTabState`.
///
/// Rules that every engine gets for free:
/// - Callbacks for a navigation other than the active one are ignored, so a
///   late failure from a superseded load never overwrites the new load.
/// - Progress is clamped, never goes backwards within a navigation, and is
///   ignored when nothing is loading.
/// - Cancellation and download interruptions end the load without an error.
/// - Committing to another host clears the favicon and title.
/// - A process exit ends any load and marks the page gone; the next
///   navigation (Reload) clears it. A gone page is never unresponsive.
public nonisolated struct BrowserTabStateMachine: Sendable {
    /// Progress shown as soon as a navigation starts, so the bar is visible.
    public static let initialProgress = 0.1

    public private(set) var state: BrowserTabState

    /// URL of the last committed document. A load stopped before it commits
    /// reverts the address to this.
    private var committedURL: URL?
    /// The error page showing when the current navigation started: a load
    /// cancelled before it commits shows it again (Chromium retries a
    /// network error on its own and may cancel that retry).
    private var errorBeforeStart: BrowserLoadError?
    /// The active navigation's own address (its start, then its redirects).
    /// The address moving off it before the load commits is a newer load's.
    private var startedURL: URL?
    /// Each frame's latest media report; `state.media` is the one the tab shows.
    private var mediaFrames = BrowserMediaFrames()

    public init(state: BrowserTabState = BrowserTabState()) {
        self.state = state
        self.committedURL = state.phase == .idle ? nil : state.url
    }

    /// Applies one event. Returns true when the state changed.
    @discardableResult
    public mutating func apply(_ event: BrowserNavigationEvent) -> Bool {
        let before = state
        reduce(event)
        if before.isLoading, !state.isLoading { state.hasEndedLoad = true }
        return state != before
    }

    private mutating func reduce(_ event: BrowserNavigationEvent) {
        switch event {
        case .started(let id, let url):
            errorBeforeStart = state.loadError
            state.processExit = nil
            (state.isUnresponsive, state.chatAnswer) = (false, .idle) // a new document has no answer running
            state.activeNavigation = id
            state.phase = .provisional
            state.progress = Self.initialProgress
            if let url { state.url = url }
            startedURL = state.url

        case .addressPending(let url):
            // Not a navigation: no phase, progress or committed address moves (an unloaded tab is not loading).
            guard !state.isLoading else { return }
            state.url = url

        case .pendingAddressWithdrawn:
            guard committedURL == nil else { return }
            state.url = nil
            startedURL = nil

        case .redirected(let id, let url):
            guard id == state.activeNavigation, let url else { return }
            state.url = url
            startedURL = url

        case .committed(let id, let url):
            guard id == state.activeNavigation else { return }
            let previousHost = committedURL?.host()
            if let url { state.url = url }
            if state.url?.host() != previousHost {
                state.faviconURL = nil
            }
            state.title = nil
            errorBeforeStart = nil
            // A new document plays nothing until its script reports.
            state.media = nil
            mediaFrames = BrowserMediaFrames()
            state.phase = .committed
            state.commits &+= 1
            state.security = Self.security(for: state.url)
            committedURL = state.url

        case .finished(let id):
            guard id == state.activeNavigation else { return }
            state.phase = .finished
            state.progress = 1
            state.activeNavigation = nil

        case .failed(let id, let error):
            guard id == state.activeNavigation else { return }
            if error.isBenignInterruption {
                // Only a cancelled retry of the failed address shows its error
                // again; a cancelled load replaced by another does not. A load
                // whose replacement's address already arrived (WebKit's URL KVO
                // before the cancellation) keeps that address; one WebKit already
                // moved back to the committed page is not a replacement.
                let replaced = state.url != startedURL && state.url != committedURL
                endWithoutError(restoresError: !replaced && error.failingURL == errorBeforeStart?.failingURL, keepsAddress: replaced)
            } else {
                state.phase = .failed(error)
                state.progress = 0
                state.activeNavigation = nil
                if error.engineShowsPage { state.commits &+= 1 } // the engine's own error page or interstitial replaces the document (an interstitial commits with no load start)
            }

        case .stopped:
            guard state.isLoading else { return }
            endWithoutError(restoresError: true)

        case .progress(let value):
            guard state.isLoading else { return }
            let clamped = min(max(value, 0), 1)
            state.progress = max(state.progress, clamped)

        case .urlChanged(let url):
            guard let url else { return }
            let previous = state.url
            state.url = url
            if state.phase != .provisional {
                committedURL = url
            }
            // A same-document change (pushState, a fragment) cannot change
            // the origin and keeps the engine's refinement (mixed content, a
            // certificate error, a dangerous site); only a new origin resets
            // the indicator to the scheme level.
            if !state.isLoading, !Self.sameOrigin(previous, url) {
                state.security = Self.security(for: url)
            }

        case .titleChanged(let title):
            let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            state.title = (trimmed?.isEmpty ?? true) ? nil : trimmed

        case .historyChanged(let back, let forward):
            state.canGoBack = back
            state.canGoForward = forward

        case .historyListed(let back, let forward):
            state.backURLs = back
            state.forwardURLs = forward

        case .faviconChanged(let url):
            state.faviconURL = url

        case .zoomChanged(let zoom):
            state.zoom = BrowserZoom.clamp(zoom)

        case .contentFullscreenChanged(let on):
            state.isContentFullscreen = on

        case .securityChanged(let security):
            state.security = security

        case .processExited(let exit):
            // Keeps the URL even when the load had not committed, so Reload
            // opens what the user asked for.
            state.processExit = exit
            (state.isUnresponsive, state.chatAnswer) = (false, .idle)
            state.media = nil
            mediaFrames = BrowserMediaFrames()
            state.progress = 0
            state.activeNavigation = nil
            if state.phase != .finished { state.phase = state.url == nil ? .idle : .finished }

        case .unresponsiveChanged(let unresponsive):
            guard state.processExit == nil else { return }
            state.isUnresponsive = unresponsive

        case .mediaChanged(let media, let frame):
            state.media = BrowserMediaState.settled(state.media, mediaFrames.apply(media, from: frame))

        case .audioMutedChanged(let muted):
            state.isAudioMuted = muted

        case .chatAnswerChanged(let answer):
            guard state.processExit == nil else { return }
            state.chatAnswer = answer

        case .pageScrolled(let y):
            guard let url = state.url else { return }
            state.scrollReport = BrowserScrollReport(url: url, y: y)
        }
    }

    private mutating func endWithoutError(restoresError: Bool, keepsAddress: Bool = false) {
        if state.phase == .provisional {
            if !keepsAddress { state.url = committedURL }
            let restored = restoresError ? errorBeforeStart : nil
            state.phase = restored.map { .failed($0) } ?? (committedURL == nil ? .idle : .finished)
        } else {
            state.phase = .finished
        }
        state.progress = 0
        state.activeNavigation = nil
    }

    static func sameOrigin(_ a: URL?, _ b: URL?) -> Bool {
        guard let a, let b else { return false }
        return a.scheme?.lowercased() == b.scheme?.lowercased() && a.host()?.lowercased() == b.host()?.lowercased()
            && a.port == b.port
    }

    /// Scheme-level security. Engines refine it with `.securityChanged` when
    /// they know about mixed content or certificate problems.
    public static func security(for url: URL?) -> BrowserSecurityState {
        switch url?.scheme?.lowercased() {
        case "https": .secure
        case "http": .insecure
        case "file", "about", "data", "blob": .local
        default: .none
        }
    }

    /// The security of a committed page from what the engine knows: mixed
    /// content, and a page loaded past an untrusted certificate the user
    /// proceeded through, which is broken ("Not secure"), as in Chrome.
    public static func security(for url: URL?, hasOnlySecureContent: Bool, certificateBypassed: Bool) -> BrowserSecurityState {
        let security = Self.security(for: url)
        guard security == .secure else { return security }
        if certificateBypassed { return .broken }
        return hasOnlySecureContent ? .secure : .mixedContent
    }
}
