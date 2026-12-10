#if DEBUG || CMUX_BENCH_HOOKS
public import CmuxNextSettings

/// `debug.page {action: "reload"}`: reloads a page in place as a web update does (`WebUpdates.look()`),
/// wherever it lies: in a tab, kept outside any window, or parked (cmux#73974).
public struct PageDebugReload {
    public init() {}
    /// `{ok: true}` after a `reload`; nil for any other action.
    @MainActor public static func answer(_ action: String?, page: PageWebView) -> JSONValue? {
        guard action == "reload" else { return nil }
        WebBundleServedViews.swapReload([page.webKitView])
        return ["ok": true]
    }
}
#endif
