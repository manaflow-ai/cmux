public import Foundation

/// Input to `BrowserTabStateMachine`. Engines translate their native
/// callbacks (WKNavigationDelegate, KVO, CEF handlers) into these events.
public nonisolated enum BrowserNavigationEvent: Hashable, Sendable, Codable {
    case started(BrowserNavigationID, url: URL?)
    /// The address a page will load once its engine has a page for it (a Chromium tab no pane showed yet): the
    /// address shows, and nothing loads or commits until the engine starts the load (`.started`).
    case addressPending(URL)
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
    /// The shown page's scrolling settled at `y` CSS pixels (``BrowserScrollReportScript``).
    case pageScrolled(Double)
}

/// Pure reducer from engine events to `BrowserTabState`, answered by the app's Rust library
/// (cmux-tui/crates/cmux-browser-rules `tab_state.rs`, with its tests) over the app FFI's JSON
/// channel (ops `browser_rules_tab_state_*`). Swift holds the machine as the Rust side writes it
/// and hands it back with each event; the wire is these types' synthesized `Codable`.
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
/// - Each frame keeps its own media report (`MediaFrames`): one frame's null
///   never erases another frame's paused video.
public nonisolated struct BrowserTabStateMachine: Sendable {
    /// Progress shown as soon as a navigation starts, so the bar is visible.
    public static let initialProgress = 0.1

    public var state: BrowserTabState { machine.state }

    private var machine: Wire

    public init(state: BrowserTabState = BrowserTabState()) {
        machine = BrowserLinkRulesFFI.call(op: "browser_rules_tab_state_new", ["state": state], as: Wire.self)
            ?? Wire(state: state)
    }

    /// Applies one event. Returns true when the state changed. An event JSON cannot carry (a NaN)
    /// changes nothing.
    @discardableResult
    public mutating func apply(_ event: BrowserNavigationEvent) -> Bool {
        guard let reply = BrowserLinkRulesFFI.call(
            op: "browser_rules_tab_state_apply", Apply(machine: machine, event: event), as: Applied.self
        ) else { return false }
        machine = reply.machine
        return reply.changed
    }

    /// Scheme-level security. Engines refine it with `.securityChanged` when
    /// they know about mixed content or certificate problems.
    public static func security(for url: URL?) -> BrowserSecurityState {
        BrowserLinkRulesFFI.call(op: "browser_rules_tab_state_security", Security(url: url), as: BrowserSecurityState.self)
            ?? .none
    }

    /// The security of a committed page from what the engine knows: mixed
    /// content, and a page loaded past an untrusted certificate the user
    /// proceeded through, which is broken ("Not secure"), as in Chrome.
    public static func security(for url: URL?, hasOnlySecureContent: Bool, certificateBypassed: Bool) -> BrowserSecurityState {
        BrowserLinkRulesFFI.call(
            op: "browser_rules_tab_state_committed_security",
            Security(url: url, hasOnlySecureContent: hasOnlySecureContent, certificateBypassed: certificateBypassed),
            as: BrowserSecurityState.self
        ) ?? .none
    }

    /// The Rust machine as it writes itself: the state, and its own fields (the last committed
    /// address, the error page showing when the load started, the load's own address, and each
    /// frame's media report), which only the Rust side reads.
    private struct Wire: Codable, Sendable {
        var state: BrowserTabState
        var committedURL: URL?
        var errorBeforeStart: BrowserLoadError?
        var startedURL: URL?
        var mediaFrames: MediaFrames?
    }

    private struct MediaFrames: Codable, Sendable {
        struct Entry: Codable, Sendable {
            var media: BrowserMediaState
            var order: UInt64
        }

        var entries: [String: Entry]
        var counter: UInt64
    }

    private struct Apply: Encodable {
        var machine: Wire
        var event: BrowserNavigationEvent
    }

    private struct Applied: Decodable {
        var machine: Wire
        var changed: Bool
    }

    private struct Security: Encodable {
        var url: URL?
        var hasOnlySecureContent = false
        var certificateBypassed = false
    }
}
