/// The native UI ops every page shares (react-pages.md 1.3). The host serves them; a page lists
/// the ones it uses in ``PageDescriptor/nativeOps``.
public nonisolated struct PageNativeOp {
    public nonisolated init() {}
    /// Runs a registry action in the app with origin `user`: `{action, args}`.
    public static let actionRun = "cmux.app.action.run"
    /// The refusal of a person-only action (``ActionDescriptor/isPersonOnly``) that a page asked
    /// for without a real click or key in the page view.
    public static let userOnlyCode = "cmux.app.user_only"
    /// Writes text to the pasteboard: `{text}`. Only within a moment of a real key, click or native
    /// context menu choice in the page view (`PageCallContext.userGesture`); otherwise refused with
    /// ``userOnlyCode``.
    public static let clipboardWrite = "cmux.app.clipboard.write"
    /// Runs `{command}` (`cut`, `copy`, `paste`, `pasteAsPlainText`) as the page view's own
    /// responder action, for a page's own text-field menu: the page never reads the pasteboard.
    /// Only on the person's click or key in the page view, each spent once. Served by the page's own
    /// route (the Channels page's `PageEditProvider`), not the shared `cmux.app.` provider.
    public static let edit = "cmux.app.edit"
    /// Stream every page may subscribe to: `{command, text?}` from the app's key dispatcher
    /// (`find`, `focusSearch`, `back`, `forward`, `reset`). The page never reads chords itself.
    public static let pageCommand = "cmux.page.command"
    /// Built in for every page (DESKTOP-FEEL, R139): a double-click on a title bar the page draws
    /// (`data-titlebar`) runs the window's title bar action (System Settings: zoom or minimize).
    public static let titleBarDoubleClick = "cmux.app.window.title_bar_double_click"
    /// Stream every page may subscribe to: `{connected}`, the page's owner link (the daemon). The
    /// current state arrives as the first event.
    public static let pageConnection = "cmux.page.connection"
    /// Built in for every page (cx-6k6cg): a small transient surface with no room in the page shows
    /// its rows past the window's edge (WebPopupHost): `show`, `update` and `hide`.
    public static let popupShow = "cmux.app.popup.show"
    public static let popupUpdate = "cmux.app.popup.update"
    public static let popupHide = "cmux.app.popup.hide"
    /// Built in for every page (RFD 0207): `{surfaces, zoom}`, the boxes of the floating surfaces the
    /// page marks `data-host-glass` (webviews ui/glass/hostGlass.ts); the page view draws the App's
    /// own glass under each (``PageHostGlassLayer``). Answers `{drawn}`.
    public static let hostGlass = "cmux.app.glass"
    /// Stream every page may subscribe to: the popup's `pick`, `highlight` and `dismiss`.
    public static let pagePopup = "cmux.page.popup"
    /// Built in for every page: a right-click menu (`ui/ContextMenu.tsx`) shown as a standard macOS
    /// menu (``WebContextMenu``); answers `{picked: id}` once it closes, `picked` null when dismissed.
    public static let contextMenu = "cmux.app.contextMenu.show"
    /// The page command the host sends each time the page's web view becomes first responder: the
    /// page focuses its primary input when nothing in it has focus (pane-focus-DESIGN.md P1).
    public static let focusContent = "focusContent"
    /// The page commands the dispatcher sends (the Settings lead's page pattern), and
    /// ``focusContent``.
    public static let commands: Set<String> = ["find", "focusSearch", "back", "forward", "reset", focusContent]
}
