public import Foundation

/// Why a cmux page shows in WebKit when `browser.defaultEngine` asks for Chromium.
///
/// Every page goes through one decision (``PageEnginePolicy``); a page that stays on WebKit names
/// one of these reasons, so the log, `cmux errors` and the debug page snapshot can say why.
public nonisolated enum PageWebKitReason: String, Sendable, Hashable, CaseIterable {
    /// The person chose WebKit (`browser.defaultEngine` is `webkit`).
    case personChoseWebKit = "setting"
    /// The agent chat and New Tab page keep their warmed WebKit host until their own Chromium port:
    /// typing latency there is measured against WebKit and a spare view is kept ready.
    case agentChat = "agent-chat"
    /// The page opens from the page host pool's parked WebKit document (``PageHostPool``), so it shows
    /// with its tab: Settings. A Chromium page is built on each open (the browser, its setup calls, the
    /// 2.4 MB bundle, the first screen's reads) and drew its first frame 270-500 ms after Cmd-, on a
    /// fleet Mac while the tab already showed (2026-11-15: "the tab shows up first, and then like a
    /// second later, the settings page actually shows up").
    case pooledInstantOpen = "pooled-instant-open"
    /// The page floats over the window as a transparent panel (the update island, the icon
    /// picker's glass panel). A Chromium page is an opaque child window that takes the keys, which
    /// cannot float over the window's backdrop or keep a panel that closes when it loses them.
    case transparentOverlay = "transparent-overlay"
    /// The host adds native behavior only a WebKit page has: its own context menu items (Home's
    /// Quote in Reply and Search the Web) or file drops it opens itself (the editor). A Chromium
    /// page has neither hook yet.
    case nativeHooks = "native-hooks"
    /// The host needs the first click in a window that is not key to reach the page
    /// (``PageEngineOptions/acceptsFirstMouse``): the onboarding window's Continue. A Chromium page's
    /// own window refuses click-through, as Chrome does on macOS, so that click only made the window
    /// key and the person had to click again (the onboarding-new-person probe, 2026-11-29: "Continue
    /// click did not move it, so I pressed Return"). It stays on WebKit until Chromium can take it.
    case firstClick = "first-click"
    /// Chromium is not available in this build or failed to start (``CEFUnavailableReason``).
    case chromiumUnavailable = "chromium-unavailable"
    /// The Chromium page did not start or never reached the host; the page reopened in WebKit.
    case chromiumFailed = "chromium-failed"
    /// Chromium's page scheme does not serve this page: only the pages the app ships are registered
    /// with it (CmuxNextApp `FirstPartyPageSchemes.descriptors`), and this page is not one.
    case notServedByChromium = "not-served-by-chromium"
    /// `web-dev.json` points cmux's pages at a dev server or an overlay (``WebDevOverride``) and this
    /// Chromium cannot serve it (``PageChromiumHosting/setLivePages(_:)`` said no): it would show
    /// the bundled folder it was handed at start, never the edit. A Chromium that can keeps the page.
    case liveWebOverride = "live-web-override"
}
