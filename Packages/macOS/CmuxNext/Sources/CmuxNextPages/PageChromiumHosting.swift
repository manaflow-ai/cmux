public import CmuxNextCompat
public import AppKit; public import CmuxNextWakeups
public import CmuxNextPageContract
public import CmuxNextSettings
public import Foundation

/// Makes Chromium pages for the page host (``PageWebView``). The app implements it with its CEF
/// engine and hands it to the page host once at startup (``PageWebView/chromiumHosting``); this
/// module does not depend on the browser module, so tests pass a fake.
@MainActor
public protocol PageChromiumHosting: AnyObject {
    /// The person's `browser.defaultEngine`, read for every new page.
    var preference: BrowserDefaultEngine { get }
    /// Whether Chromium can host a page now: false when the build has no Chromium or it failed to
    /// start.
    var isAvailable: Bool { get }
    /// App health's feed for every page view made with this host (the one host every page view takes
    /// at init); nil: its pages report nothing.
    var healthFeed: (any PageHealthFeed)? { get }
    /// Whether Chromium's `cmux-page://` scheme serves `page` (its bundled folder is registered).
    ///
    /// - Parameter page: The page to show.
    /// - Returns: True when a Chromium page can load it.
    func serves(_ page: PageDescriptor) -> Bool
    /// Makes an empty Chromium page for `page` and returns once its browser exists, before any
    /// document loads, so the host can set the page up
    /// (``ChromiumPageHostBridge/setUp(documentScripts:)``) and then call
    /// ``PageChromiumPage/load(_:)``. Async because Chromium starts on its first page.
    ///
    /// - Parameter page: The page's descriptor (its origin and policy).
    /// - Returns: The live page.
    /// - Throws: When Chromium cannot start or the browser is not created.
    func makePage(_ page: PageDescriptor) async throws -> any PageChromiumPage
    /// `page`'s Chromium page attached after the page showed (a cold New Tab page at the first Cmd-N
    /// of a launch), so the view that takes its keyboard (``PageWebView/focusView``) changed under it.
    /// The app applies the focus model of the pane whose own page `page` is again, which hands the
    /// keys to the Chromium page in one key change.
    ///
    /// - Parameter page: The page whose keyboard view changed.
    /// - Returns: Whether a focus model owns `page`'s keys; if not, the page takes the keyboard itself
    ///   when its WebKit view had it.
    func focusViewChanged(_ page: PageWebView) -> Bool
    /// Sends every file of a Chromium page to its page host (``PageWebView/chromiumResource(_:range:)``)
    /// while `live`, so the live web loop (``WebDevOverride``) serves Chromium pages as it serves
    /// WebKit ones. Returns false when this Chromium cannot (its pages then open in WebKit).
    func setLivePages(_ live: Bool) -> Bool
    /// Opens the developer tools of the cmux page `view` shows (a ``PageWebView``, or a page's own
    /// `WKWebView`) and starts picking an element: Chromium DevTools for a page in Chromium, Web
    /// Inspector for one in WebKit. The page's Inspect Element row calls it (``PageDeveloperTools``).
    ///
    /// - Parameter view: The page's view.
    func inspectPage(_ view: NSView)
}

extension PageChromiumPage {
    /// No clip: the page shows as a plain rectangle.
    public var windowClip: CGPath? { nil }
    /// Not hosted: the page draws in Chromium's child window.
    public var drawsInHostLayer: Bool { false }
    /// No detached state: the page's frames show where its view is.
    public var drawsInWindow: Bool { true }
    /// No docked DevTools: the page has its whole view.
    public var dockedDevTools: (page: CGRect, devTools: CGRect)? { nil }
    /// No DevTools image.
    public func devToolsImage() async -> CGImage? { nil }

    public func restartRenderer() { reload() }

    public var isUnresponsive: Bool { false }
}

extension PageChromiumHosting {
    /// No app health feed: the host's pages report nothing.
    public var healthFeed: (any PageHealthFeed)? { nil }

    /// No focus model: the page keeps its keyboard itself.
    public func focusViewChanged(_ page: PageWebView) -> Bool { false }
    public func setLivePages(_ live: Bool) -> Bool { false }
    /// No inspector: the row does nothing.
    public func inspectPage(_ view: NSView) {}
}

/// One Chromium page the page host shows. The page host drives it only through this protocol
/// and the DevTools protocol (``devTools(_:params:)``), so a CEF tab or a fake in tests both fit.
@MainActor
public protocol PageChromiumPage: AnyObject {
    /// The view to place where the page shows (Chromium's view tracks it).
    var contentView: NSView { get }
    /// Receives the page's raw DevTools protocol events and its load and crash events. Set it
    /// before the first ``devTools(_:params:)`` call.
    var onEvent: ((PageChromiumEvent) -> Void)? { get set }
    /// Answers the page's requests for its dynamic paths (``PageDescriptor/dynamicPrefixes``):
    /// Chromium asks it for every request under one, with the request's `Range` header (nil when
    /// none; a `<video>` asks one range at a time), and a nil answerer is a 404. The host sets it
    /// before the first ``load(_:)``.
    var resources: (@MainActor (URL, String?) async -> PageChromiumResponse)? { get set }
    /// Answers a request for a dynamic path at once, in the turn it arrives, when it can
    /// (``PageReadyResourceSource``); nil from it, or no answerer, asks ``resources``.
    var readyResources: (@MainActor (URL) -> PageChromiumResponse?)? { get set }
    /// Hands a request for a dynamic path to a read off the main actor, in the turn it arrives,
    /// when it can (``PageDetachedResourceSource``); nil from it, or no answerer, asks ``resources``.
    var detachedResources: (@MainActor (URL, String?) -> (@Sendable () async -> PageChromiumResponse)?)? { get set }
    /// Rects in ``contentView``'s coordinates where native UI of the host window shows over the
    /// page. A Chromium page is a child window above the whole host window, so the page window
    /// leaves these rects uncovered: the native view under them shows there and takes the mouse
    /// (a chat's pane tabs while the chat shares the tab row, ``PageWebView/nativeRects``).
    var occlusionRects: [CGRect] { get set }
    /// The shape the page window shows the page in, in window coordinates (a pane scrolled under
    /// a docked column shows only its uncovered part); nil when the page shows as a plain
    /// rectangle. A window image paints the page's image only inside it.
    var windowClip: CGPath? { get }
    /// Whether Chromium's pixels for the page show in the host window's own layer tree now (layer hosting: a
    /// `CALayerHost` under ``contentView``), so a layer clip over the page cuts them; false while they show in
    /// Chromium's child window, which no layer clip cuts (``PageWebView/drawsInOwnWindow``).
    var drawsInHostLayer: Bool { get }
    /// Whether Chromium's frames for the page reach the host window where the page's view is now: the page is the
    /// shown tab of a host view in a window, and that view is attached and inside the window (not detached or parked
    /// outside it). A frame the page reports while this is false is not on screen. Default: true (no such state).
    var drawsInWindow: Bool { get }
    /// The page's own area and its docked DevTools' area, in ``contentView``'s coordinates, while
    /// DevTools are docked beside the page (Inspect Element); nil otherwise. A window image paints
    /// the page's image only in the page's area, and the DevTools' own image in theirs.
    var dockedDevTools: (page: CGRect, devTools: CGRect)? { get }
    /// The docked DevTools as Chromium drew them (their frontend's `Page.captureScreenshot`); nil
    /// with none docked or when Chromium gives no image.
    func devToolsImage() async -> CGImage?
    /// Runs a DevTools protocol method and returns its JSON result.
    ///
    /// - Parameters:
    ///   - method: The method (`Runtime.evaluate`).
    ///   - params: Its params.
    /// - Returns: The method's JSON result.
    /// - Throws: When the page is gone or the method fails.
    func devTools(_ method: String, params: [String: any Sendable]) async throws -> String
    /// Sends a DevTools protocol method now, after every call sent before it, and returns what awaits its JSON
    /// result (throwing as ``devTools(_:params:)`` does). Calls started one after another in one turn reach the
    /// page in that order, and their answers come in about one round trip instead of one each
    /// (``ChromiumPageHostBridge/startSetUp(documentScripts:)``).
    func startDevTools(_ method: String, params: [String: any Sendable]) -> @MainActor () async throws -> String
    /// Runs a bounded long-lived evaluation (a DEBUG DOM waiter) beyond the ordinary short-call deadline.
    func devTools(_ method: String, params: [String: any Sendable], timeout: Duration) async throws -> String
    /// Calls the function text `declaration` with `texts` as its one array argument in the page's main world, without
    /// a DevTools envelope for the main thread to parse (RFD 0226). False when this host cannot (the caller uses
    /// `Runtime.callFunctionOn`); throws when the page did not answer or the function did not run.
    func pageCall(_ declaration: String, texts: [String]) async throws -> Bool
    #if DEBUG || CMUX_BENCH_HOOKS
    /// Posts native AppKit input to this page, in view points from its top-left. False when no page window is shown.
    func debugPress(at point: NSPoint) -> Bool
    #endif
    /// Loads `url` in the page.
    func load(_ url: URL)
    /// Reloads the document.
    func reload()
    /// App health's `restartRenderer`: ends a renderer that stopped answering and brings the page
    /// back in a new one (the default: a plain reload).
    func restartRenderer()
    /// Whether Chromium's hang monitor says the page's renderer stopped answering (observable: the
    /// page view follows it for app health's renderer part). The default: never.
    var isUnresponsive: Bool { get }
    /// Sets the page zoom (1 is 100%).
    func setZoom(_ zoom: Double)
    /// Gives or takes the keyboard focus.
    func setFocused(_ focused: Bool)
    /// Whether the page has the keyboard (a Chromium page takes it in its own child window).
    var hasKeys: Bool { get }
    /// Shows or hides and pauses the page.
    func setVisible(_ visible: Bool)
    /// Makes the page see-through (true) or gives it its opaque page color back: where the document
    /// draws no background of its own, the view under the page shows, as under a WebKit page that
    /// draws no background.
    func setSeeThrough(_ seeThrough: Bool)
    /// Whether the page's file choosers come to the app's own panel (on: its picks are reported as
    /// ``PageChromiumEvent/filesChosen(_:)``) or stay Chromium's panel with its accept filters (off,
    /// the default). Only this page's choosers change.
    func setAnswersFileChooser(_ on: Bool)
    /// Tears the page down. Idempotent.
    func close()
}

/// What a Chromium page reports to the page host.
public nonisolated enum PageChromiumEvent: Sendable, Equatable {
    /// A raw DevTools protocol message (an event of a domain the host turned on).
    case devTools(String)
    /// A new main-frame document committed at `url`.
    case committed(URL?)
    /// The document finished loading.
    case finished
    /// The page's render process ended.
    case crashed
    /// The Chromium browser itself went away (not closed by the host): the page cannot come back
    /// in Chromium.
    case ended
    /// The Chromium engine stopped for the app's quit (`CEFRuntime.shutdown` closed every browser): the page is
    /// not reopened in WebKit, and no crash is reported. Each quit was logged as every Chromium page's crash and
    /// started a WebKit load of each while the app quit (Leo's Mac, 2026-11-21: four quits read as four
    /// "chromium-failed" New Tab pages).
    case engineStopped
    /// The page asked to open `url` in a new tab or window (`window.open`, a `target=_blank` link).
    case openRequested(URL)
    /// A drag of these files from outside the app entered the page (their paths, which the page
    /// itself never learns). The page still gets the drag.
    case filesDragged([URL])
    /// The drag of files that entered the page ended natively: in a drop on the page (the pane's
    /// AppKit `performDragOperation`, with the drop's event in dispatch) or not (it left the page or
    /// was cancelled). Page script cannot make one; only a drop backs the page's drop message.
    case dragEnded(dropped: Bool)
    /// A real key or mouse event reached the page (its `systemUptime`): what backs a page call as the
    /// person's gesture (``PageWebView/lastUserEventUptime``). Page script cannot make one. `press`:
    /// a mouse down or a key down the page itself receives, the only input its health listener
    /// answers (`pageHealth.ts` counts keydown and pointerdown), so the only one App health may time:
    /// a release, drag, menu pick, drop or a key the host kept, timed, left a resting page silent,
    /// and health reloaded it 10 s later, blank for a moment (#66860).
    case userInput(TimeInterval, press: Bool)
    /// The person right-clicked in the page: the host shows its own menu (``PageChromiumContextMenu``).
    case contextMenu(PageChromiumContextMenu)
    /// The person pressed Cmd-V in the page, before Chromium pastes (an AppKit key event is in
    /// dispatch: page script cannot make one).
    case pasted
    /// The person picked these files in the app's panel for the page's file input
    /// (``PageChromiumPage/setAnswersFileChooser(_:)``), before the page gets them.
    case filesChosen([URL])
}

extension PageChromiumPage {
    /// Hosts without a separate deadline use their ordinary DevTools transport.
    public func devTools(_ method: String, params: [String: any Sendable], timeout: Duration) async throws -> String {
        try await devTools(method, params: params)
    }

    /// Hosts without page calls push over DevTools.
    public func pageCall(_ declaration: String, texts: [String]) async throws -> Bool { false }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// A host must explicitly provide native input; a placement view is not necessarily the renderer's input view.
    public func debugPress(at point: NSPoint) -> Bool { false }
    #endif
}

public extension PageChromiumPage {
    /// A page that answers nothing at once (a fake in tests) sends every request to ``resources``.
    var readyResources: (@MainActor (URL) -> PageChromiumResponse?)? {
        get { nil }
        set {}
    }

    /// A page that reads nothing off the main actor (a fake in tests) sends every request to ``resources``.
    var detachedResources: (@MainActor (URL, String?) -> (@Sendable () async -> PageChromiumResponse)?)? {
        get { nil }
        set {}
    }
}
