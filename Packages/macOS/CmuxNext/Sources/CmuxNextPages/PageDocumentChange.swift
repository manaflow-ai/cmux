/// Who asked for a page's reload, as the agent pane's ring names it (`reload` lines, ``AgentPageFlickerLog``), so
/// the ring alone tells every reload's caller.
public enum PageReloadCause: String, Sendable {
    /// App health's repair (`reloadPage`, or a load of a page whose process ended).
    case appHealth = "app.health"
    /// A web update or the live web loop reloading a page into the web served now.
    case webUpdate = "web-update"
    /// The person's reload (Cmd-R, "Agent Chat: Reload", the crash notice's Reload).
    case user
    /// The host's own retry of a page whose process ended.
    case crashRetry = "crash-retry"
}

extension PageWebView {
    /// The cause of the reload starting now, once; nil when none was set (a page's own reload).
    public func takeReloadCause() -> PageReloadCause? {
        defer { reloadCause = nil }
        return reloadCause
    }
}

/// Why a page's document is about to change or is gone (``PageWebView/onDocumentWillChange``).
public enum PageDocumentChange: String, Sendable {
    /// A reload was asked for (the host, app health's `reloadPage`, a live web override, a crash retry); the old
    /// document still draws until the new one commits.
    case reload
    /// The renderer ended (WebKit's web content process, Chromium's renderer or browser): nothing draws now.
    case contentEnded = "content-ended"
    /// App health ended the renderer to repair the page (`restartRenderer`); it loads again by itself.
    case rendererRestart = "renderer-restart"
    /// A new main-frame document committed (either engine): it has not painted yet.
    case committed
}
