import Foundation

/// Engine options a page asks for. Each engine maps them (WebKit today, CEF later); an engine
/// without the option ignores it.
public nonisolated struct PageEngineOptions: Sendable, Equatable {
    /// Render at the display's full rate instead of the rate nearest 60 fps (the agent pane's
    /// render rate). Off by default.
    public var fullFrameRate: Bool
    /// Keeps this page on WebKit whatever `browser.defaultEngine` says, for this reason (the update
    /// island floats over the window: ``PageWebKitReason/transparentOverlay``). Nil lets
    /// ``PageEnginePolicy`` decide.
    public var requiresWebKit: PageWebKitReason?
    /// The agent chat's Chromium spike (the `agent.chromium` Debug toggle): lifts
    /// ``PageWebKitReason/agentChat``, so the agent page follows ``PageEnginePolicy`` as any other
    /// page does. Off by default.
    public var chromiumAgentChat: Bool
    /// A first click in a window that is not key reaches the page even when its descriptor does
    /// not opt in (``PageDescriptor/acceptsFirstMouse``): a page in the window's chrome, such as
    /// the sidebar's Updated card, while a Chromium page's own window holds the key. Only WebKit can
    /// take it, so the page shows there (``PageWebKitReason/firstClick``). Off by default.
    public var acceptsFirstMouse: Bool
    /// The page keeps the web update it loaded with until it closes: a newer one never reloads it in place
    /// (``WebBundleServedViews/keepLoadedTree(_:)``). For a small page always in sight, such as the sidebar's
    /// Updated card, which a reload blanked for a few frames at every merge (Leo 2026-11-07: "this updated to
    /// nightly thing also sometimes flickers"). Off by default.
    public var keepsLoadedWeb: Bool

    public init(fullFrameRate: Bool = false, requiresWebKit: PageWebKitReason? = nil, chromiumAgentChat: Bool = false,
                acceptsFirstMouse: Bool = false, keepsLoadedWeb: Bool = false) {
        self.fullFrameRate = fullFrameRate
        self.requiresWebKit = requiresWebKit
        self.chromiumAgentChat = chromiumAgentChat
        self.acceptsFirstMouse = acceptsFirstMouse
        self.keepsLoadedWeb = keepsLoadedWeb
    }

    public static let standard = PageEngineOptions()

    /// WebKit's feature that renders a page at the display-rate divisor nearest 60 fps.
    public static let near60FPSFeature = "PreferPageRenderingUpdatesNear60FPSEnabled"  // WebKitRenderRate.near60FPSFeature
}
