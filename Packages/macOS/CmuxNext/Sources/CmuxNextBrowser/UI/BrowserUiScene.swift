#if DEBUG
public import AppKit

/// DEBUG ONLY: the UI shell's Browser scene (Prototypes/UiLayerHost `cmux-ui-browser --shoot DIR --scene
/// browser-chrome`, goal auto-ui-preview-under-60s): the real pane chrome (``BrowserChromeView``: toolbar, address
/// bar, buttons) over an in-memory tab (``MockBrowserEngine``) on a secure page, and the load error page cmux draws
/// over a WebKit tab, each in a window of its own. A push to CmuxNextBrowser gets its before and after from these,
/// built without the app (no CEF, no WebKit page).
@MainActor
public struct BrowserUiScene {
    public init() {}
    /// Opens the scene's windows (each a new window: the shooter draws every window a scene opens) and returns what
    /// the caller keeps alive for the shot.
    public static func show() -> [AnyObject] {
        var held: [AnyObject] = []
        let engine = MockBrowserEngine(kind: .webkit)
        let tab = engine.makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://cmux.dev/docs/browser")))
        tab.simulate(.titleChanged("Browser - cmux docs"))
        tab.simulate(.securityChanged(.secure))
        tab.simulate(.historyChanged(canGoBack: true, canGoForward: false))
        let chrome = BrowserChromeView(tab: tab)
        held.append(open(chrome, title: "Chrome", size: NSSize(width: 960, height: 420)))
        held.append(engine)

        let error = LoadErrorView(frame: .zero)
        error.show(BrowserLoadError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost,
                                    message: "A server with the specified hostname could not be found.",
                                    failingURL: URL(string: "https://staging.cmux.invalid/")))
        held.append(open(error, title: "Load error", size: NSSize(width: 640, height: 360)))
        held += newTabBars()
        return held
    }

    /// The New Tab page's bar (``NewTabOmnibarRow``) and a new browser tab's (⇧⌘L), at one width: one row to the pixel.
    private static func newTabBars() -> [AnyObject] {
        let clip = NSView()
        let actions = NewTabOmnibarRow.Actions(open: { _, _ in }, focusPage: {}, press: { _, _ in }, extensions: { nil })
        let row = NewTabOmnibarRow(key: "scene-new-tab", cardClip: clip, suggestions: { _ in OmniboxSuggestionEngine() },
                                   history: nil, actions: actions)
        let engine = MockBrowserEngine(kind: .webkit)
        let tab = engine.makeMockTab(BrowserTabConfiguration(initialURL: nil))
        let chrome = BrowserChromeView(tab: tab)
        let size = NSSize(width: 960, height: 120)
        return [open(row, title: "New Tab page bar", size: NSSize(width: size.width, height: max(row.chrome.toolbarRowHeight, 40))),
                open(chrome, title: "New browser tab (⇧⌘L)", size: size), engine, clip]
    }

    private static func open(_ view: NSView, title: String, size: NSSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.title = "Browser: \(title)"
        window.isReleasedWhenClosed = false
        view.frame = NSRect(origin: .zero, size: size)
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        window.orderFrontRegardless()
        view.layoutSubtreeIfNeeded()
        return window
    }
}
#endif
