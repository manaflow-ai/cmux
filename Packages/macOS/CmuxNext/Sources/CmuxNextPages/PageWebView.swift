public import AppKit
import CmuxNextCompat
public import CmuxNextDesign
public import CmuxNextSettings
import Observation
import os
import CmuxNextErrorJournal
public import WebKit
import CmuxNextWakeups

/// A view that is a cmux page. The key dispatcher reads it to know the focused surface is a page
/// (`surfaceKind == page`); a page view adds no key handling of its own.
@MainActor
public protocol PageSurface: AnyObject {
    var pageID: String { get }
}

/// One React page in a tab or app screen (plans/cmux-next/react-pages.md 1): a transparent
/// WKWebView over the window's one backdrop (windows.md "One backdrop rule"), loading
/// `cmux-page://<id>/` from the bundled page, with the shared web theme (`WebTheme`, from this
/// view's theme scope) and the
/// engine-neutral bridge (``PageHostBridge`` + ``PageRouter``).
///
/// Absorbs the Settings lead's `SettingsWebPageView` (branch feat-cmux-next-settings-react):
/// transparency, the scheme-handler origin, the main-frame and origin check, the debug state and snapshot.
@MainActor
public final class PageWebView: NSView, PageSurface, WKNavigationDelegate {
    public internal(set) var descriptor: PageDescriptor
    /// The engine options the page was made with (``PageEngineOptions``).
    public let engineOptions: PageEngineOptions
    public let router: PageRouter
    var _webView: PageWKWebView?
    /// The underlying WebKit view if it has been materialized; nil on healthy Chromium pages that
    /// never fell back to WebKit (avoids ~15 ms main-thread `WKWebView` construction & window attach).
    var webViewIfLoaded: PageWKWebView? { _webView }
    public var webKitViewIfLoaded: WKWebView? { _webView }
    var webView: PageWKWebView { ensureWebView() }
    public var webKitView: WKWebView { ensureWebView() }
    /// Whether the document can take typing yet (the dispatcher's type-ahead).
    public let inputReadiness: PageInputReadiness
    /// The WebKit bridge, materialized lazily on Chromium pages only if WebKit is ever needed.
    var webKitBridge: (any PageHostBridge)?
    var bridge: any PageHostBridge { ensureWebKitBridge() }
    /// Blueprint kept on Chromium-first pages so WebKit can still materialize on fallback or
    /// explicit `webKitView` access with identical configuration and document scripts.
    struct WebKitBlueprint {
        let root: URL
        let documentAttributes: [String: String]
        let overlayProcess: PageOverlayProcess?
    }
    var webKitBlueprint: WebKitBlueprint?
    var storedDocumentAttributes: [String: String] = [:]
    var storedRefusesKeyFocus = false
    var storedPassesScrollWheel = false
    var storedFileDrop: PageFileDrop?
    var storedContextMenuEditor: (@MainActor (NSMenu) -> Void)?
    /// Delivers router envelopes in order, rendering large ones off the main actor.
    let scripts: PageScriptPipeline
    /// The bridge the script FIFO and ``evaluateInPage(_:)`` use: WebKit's, or Chromium's while a
    /// Chromium page shows the document.
    let scriptTarget: PageScriptTarget
    /// The engine the page shows in and, for WebKit, why (``PageEnginePolicy``).
    public internal(set) var engineDecision: PageEngineDecision { didSet { if oldValue.engine != engineDecision.engine { superview?.needsLayout = true } } }
    /// The Chromium page while one shows the document (PageWebView+Chromium.swift). Its host places the page by its engine: it lays out again.
    var chromiumSession: PageChromiumSession? { didSet { if (oldValue == nil) != (chromiumSession == nil) { superview?.needsLayout = true } } }
    /// App health's feed for this page, from the page host it was made with (``PageChromiumHosting/healthFeed``).
    public internal(set) var healthFeed: (any PageHealthFeed)?
    /// Rects in this view's coordinates where native UI of the window shows over the page
    /// (PageWebView+NativeRects.swift): a Chromium page leaves them uncovered. WebKit draws in the
    /// window's own view tree, under that UI, and needs none.
    public var nativeRects: [CGRect] = [] {
        didSet { if nativeRects != oldValue { applyNativeRects() } }
    }
    /// Per-page language override; nil follows `DesignSettings.shared.appLanguage`.
    public var languageOverride: PageLanguageOverride? {
        didSet { if languageOverride != oldValue { applyLanguage() } }
    }
    /// Called after the page's effective visibility changes. Owners use this to revoke native
    /// page proofs on hide/detach and rebind them after the Chromium document is visible again.
    public var onVisibilityChanged: (@MainActor (Bool) -> Void)?
    /// The host keeps the page drawn while no pane shows it (``setDrawnAway(_:)``): to the page and to
    /// its owner it is hidden, though its engine still draws it, off screen.
    public internal(set) var isDrawnAway = false
    /// The Chromium host this page started in: told when its Chromium page attached
    /// (``PageChromiumHosting/focusViewChanged(_:)``).
    weak var chromiumFocusHost: (any PageChromiumHosting)?
    /// The isolated question-key channel changed: its Chromium execution context was destroyed, or
    /// the channel became ready at the end of the page's Chromium setup. Owners bind again against
    /// the current channel and document context.
    public var onQuestionKeyChannelChanged: (@MainActor () -> Void)?
    /// The file of the last drag from outside that entered the Chromium page and that ``fileDrop``
    /// takes, with when it entered; the page's drop opens it once.
    var chromiumDragFile: (url: URL, at: Date)?
    /// Shows the Chromium page's context menu at a point of this view (tests capture it).
    var chromiumMenuPresenter: @MainActor (NSMenu, NSPoint, NSView) -> Void = { menu, point, view in
        menu.popUpAtPointer(point, in: view)
    }
    /// Making the Chromium page (cancelled when the view closes or falls back).
    var chromiumStart: Task<Void, Never>?
    /// How long a Chromium page may take to reach the host before the view falls back to WebKit.
    var chromiumDeadline: Duration = .seconds(8)
    /// The deadline's clock (tests pass one that returns at once or never).
    var chromiumClock: any Clock<Duration> = ContinuousClock()
    /// How long ``callPageScript(_:arguments:timeout:)`` waits for a Chromium start still in flight before it
    /// gives up and returns nil (on ``chromiumClock``): about a page script's own 5 s hook wait.
    var chromiumScriptWait: Duration = .seconds(5)
    /// Makes Chromium pages; the app sets it once at startup (its composition root). Nil keeps every
    /// page on WebKit (tests, a build without Chromium).
    public static var chromiumHosting: (any PageChromiumHosting)?
    /// The app's made-ahead open panel for a page's `<input type="file">`; the app sets it once at startup with
    /// ``chromiumHosting`` (its composition root). Nil: a file input does nothing (tests).
    public static var openPanel: MadeAheadOpenPanel?
    /// Inspect Element in this page's menu (``PageDeveloperTools``): the person's setting and the
    /// app's inspector by default; a test passes its own.
    var developerTools = PageDeveloperTools()
    /// This page's file chooser (its web view holds the UI delegate weakly).
    private(set) var fileChooser: PageOpenPanel?
    var loaded = false
    /// A main-frame load started and has not committed: `loaded` is still the outgoing document's (cmux#73974).
    var navigationPending = false
    /// The tab closed (``close()``): its web view is retired and never loads again.
    var isClosed = false
    var loadWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    var shouldFocusOnAttach = false
    /// The page's popup past the window's edge (PageWebView+Popup.swift), made on first use.
    var popupHost: WebPopupHost?
    /// The App's glass under the page's marked surfaces (PageWebView+HostGlass.swift), made on first report.
    var hostGlassLayer: PageHostGlassLayer?
    /// The last theme payload sent, so a redraw that changes nothing sends nothing.
    private var appliedTheme: String?
    /// Pushes every color change of this view's scope to the page, shown or hidden, so a page
    /// shown after a change paints its first frame in the new colors (cx-8w027.12).
    private lazy var themeFollower = ThemeFollower(self) { [weak self] in self?.applyTheme() }
    /// The wallpaper still the page's glass lenses (`cmuxTheme.backdrop`), pushed after each theme.
    private lazy var glassFeed = GlassBackdropFeed(host: self, zoom: { [weak self] in self?.pageZoom ?? 1 }) { [weak self] in self?.evaluateInPage($0) }
    private var uiScaleObservation: OwnedTask? // a reassign and the page's release cancel it (on any thread)
    /// The static status look (`WebTheme.statusIndicators`): the setting and Reduce Motion.
    private var statusLookObservation: OwnedTask?
    private var reduceMotionObservers: [MainActorObservation] = []
    /// Runs after each zoom change (the interface scale, the additional zoom): a host that sizes the
    /// page in points from its CSS px reports takes them again.
    public var onZoomChange: (() -> Void)?
    /// Optional document-start script evaluated once when Chromium sets up the initial document
    /// (e.g. injecting `window.__cmuxNewTabContext` so cold New Tab loads skip the `newTab.context` round trip).
    public var initialDocumentScript: (() -> String?)?
    public var additionalZoom: Double = 1 {
        didSet { if additionalZoom != oldValue { applyUIScale() } }
    }
    /// False for a page inside native chrome that lays it out in points (a browser chrome
    /// surface): its CSS pixel stays one point at every `uiScale`, so the sizes it reports and
    /// the metrics it is given match the native card around it.
    /// The page never becomes first responder (``PageWKWebView/refusesKeyFocus``): a strip of chrome
    /// such as the bookmarks bar, whose clicks leave the keys where they were.
    public var refusesKeyFocus: Bool {
        get { _webView?.refusesKeyFocus ?? storedRefusesKeyFocus }
        set {
            storedRefusesKeyFocus = newValue
            _webView?.refusesKeyFocus = newValue
        }
    }

    /// The page never scrolls itself; scrolls over it go to the native scroll view around it
    /// (``PageWKWebView/passesScrollWheel``): a strip inside a native list, such as the sidebar's chat history.
    public var passesScrollWheel: Bool {
        get { _webView?.passesScrollWheel ?? storedPassesScrollWheel }
        set {
            storedPassesScrollWheel = newValue
            _webView?.passesScrollWheel = newValue
        }
    }

    public var followsUIScale = true {
        didSet { if followsUIScale != oldValue { applyUIScale() } }
    }
    /// True for a page that belongs to the Chief chat (``PageDescriptor/followsChatZoom``: Bring your
    /// history, shown over Home at first launch): Agent Chat Zoom (`agentPane.zoom`) scales it too, as it scales an agent chat and the
    /// Chief chat, so it keeps their size and Cmd-= / Cmd-- / Cmd-0 on it (`home.zoomIn`) zoom it live.
    public var followsChatZoom = false {
        didSet {
            guard followsChatZoom != oldValue else { return }
            observeUIScale() // track `agentPane.zoom` only while the page follows it
            applyUIScale()
        }
    }
    let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "page")
    /// Answers the page's dynamic prefixes (``PageDescriptor/dynamicPrefixes``); the scheme
    /// handler holds it weakly, so the view keeps it alive.
    var dynamicResources: (any PageDynamicResourceSource)?
    /// True when this view came from ``PageHostPool`` and may be rebound to another bundled page.
    public let isPooled: Bool
    var pooledOwner: PagePooledOwner?
    /// Whether a pooled host has received real user input (a key or mouse event) since its claim.
    /// Page messages do not count: a parked page mounts when it is shown, so every claim starts
    /// with its own subscriptions and reads; the parking reset drops those and clears storage.
    public internal(set) var touched = false
    /// Prepared page activity does not count as user activity while the view is parked.
    public internal(set) var countsTouches = true
    /// A navigation to any other origin (a link in the page): the host opens it in a browser tab.
    public var onOpenExternal: ((URL) -> Void)?
    /// The modifier keys of the click whose link ``onOpenExternal`` is opening (Shift-Command: the other browser).
    public internal(set) var externalLinkModifiers: NSEvent.ModifierFlags = []
    /// Decides navigations outside the page's origin (``PageNavigation/policy(for:page:userClicked:mainFrame:hook:)``).
    public var onNavigate: ((PageNavigation) -> PageNavigation.Policy)?
    /// The page's web content crashed. `reloading` is false once it crashed more often than
    /// ``PageCrashReloads`` allows: the page is not reloaded, and the host shows its notice (with a
    /// button that calls ``reloadAfterCrashes()``).
    public var onCrash: ((PageWebView, _ reloading: Bool) -> Void)?
    /// A document finished loading in the page (either engine): the page lives, so a host that
    /// shows a crash notice for it takes the notice away (a host route, a retarget or a WebKit
    /// fallback can load the page again without the notice's Reload).
    public var onDocumentLoaded: (@MainActor () -> Void)?
    /// The page's document is about to be replaced or is gone (``PageDocumentChange``): a reload asked for in
    /// either engine, the renderer ended, or a new document committed. Told before the page acts, so a host
    /// can keep a picture of the last frame on screen until the new document paints (Leo 2026-11-22: a reload
    /// of every chat "compLETELY blanked out this agent chat").
    public var onDocumentWillChange: (@MainActor (PageDocumentChange) -> Void)?
    /// Who asked for the reload about to start (``PageReloadCause``), for the host's ring line at its
    /// ``onDocumentWillChange`` `.reload`; the host takes it (``takeReloadCause()``).
    public internal(set) var reloadCause: PageReloadCause?
    /// Why the last crash reported to ``onCrash`` ended the page's process (WebKit's reason and
    /// pid); nil before any crash.
    public internal(set) var lastTermination: PageTermination?
    /// The last WebContent pid seen at a finished load: WebKit may report 0 for a process that ended.
    public internal(set) var knownWebContentPid: Int32 = 0
    /// Whether a crashed page reloads by itself (up to ``PageCrashReloads/limit``). A host whose page
    /// holds the person's state (the agent chat: an open menu, the caret, an IME composition) sets it
    /// false: every crash shows its notice, and only its Reload button reloads.
    public var reloadsAfterCrash = true
    /// Whether the page holds edits its host has not saved (a file page's document). App health never
    /// reloads or restarts such a page by itself: a reload would read the file again and drop them.
    /// They stay in the recovery draft and the quit hook; the person closes or saves the tab.
    public var holdsUnsavedEdits: () -> Bool = { false }
    /// The daemon tab the page shows (the agent chat's), nil for a page in no tab.
    public var healthTabKey: @MainActor () -> String? = { nil }
    public var onLaunchStep: (@MainActor (String) -> Void)? // `chat_page.<step>` launch marks (AgentPanePageHost; chatLaunchMark)
    /// The page's own last word on unsaved edits (its heartbeat's `edits`: an editor that marked
    /// itself `[data-cmux-unsaved-edits]`, the Cloud page's file editor), kept until the next beat.
    public internal(set) var reportsUnsavedEdits = false
    /// Unsaved edits the host or the page knows of: app health's repairs leave such a page alone.
    public var holdsEdits: Bool { reportsUnsavedEdits || holdsUnsavedEdits() }
    /// The surface whose web theme the page gets (`--cmux-*`; nil: the scope's own), for a page that
    /// shows a surface with its own overrides (the agent pane: new tab page, then agent chat).
    /// `data-*` attributes of `<html>` the host keeps current (`setDocumentAttribute`): set again
    /// on every new document.
    public internal(set) var liveDocumentAttributes: [String: String] = [:]

    public var themeSurface: SurfaceKind? {
        didSet { if themeSurface != oldValue { refreshDocumentStartTheme(); applyTheme() } }
    }
    /// File drops the host opens itself (``PageFileDrop``); nil gives every drop to the page.
    public var fileDrop: PageFileDrop? {
        get { _webView?.fileDrop ?? storedFileDrop }
        set {
            storedFileDrop = newValue
            _webView?.fileDrop = newValue
        }
    }
    /// Called with their file URLs when files are dropped on the page itself (not a ``fileDrop`` the
    /// host opens): a real gesture page script can't make. In WebKit, with the drop's event in
    /// dispatch; in Chromium, from the page's drop message, and only right after a native drop of
    /// a drag the host saw enter (``PageChromiumEvent/filesDragged(_:)`` then
    /// ``PageChromiumEvent/dragEnded(dropped:)``, within ``chromiumDropConfirmation``), its files
    /// once, with that drop's event in ``droppedEvent``.
    public var onFilesDropped: (@MainActor ([URL]) -> Void)? {
        didSet { _webView?.onFilesDropped = onFilesDropped }
    }
    /// Called with their file URLs when the person picks files in the page's file input
    /// (``PageOpenPanel``, or the app's panel for a Chromium page), before the page gets them: a
    /// pick page script can't make. A Chromium page answers its choosers itself only while it is set.
    public var onFilesChosen: (@MainActor ([URL]) -> Void)? {
        didSet {
            fileChooser?.onChosen = onFilesChosen
            chromiumSession?.page.setAnswersFileChooser(onFilesChosen != nil)
        }
    }
    /// Called when a paste (Cmd-V, Edit > Paste) is about to reach the page, before it pastes: in
    /// WebKit from the view; in Chromium from its Cmd-V and our own menu's Paste
    /// (``chromiumPasted()``), each with the person's event in dispatch.
    public var onPaste: (@MainActor () -> Void)? {
        didSet { _webView?.onPaste = onPaste }
    }
    /// The files of the last drag from outside that entered the Chromium page, with when it
    /// entered; the page's drop reports them once (``onFilesDropped``).
    var chromiumDragged: (urls: [URL], at: Date)?
    /// While ``onFilesDropped`` runs for a Chromium page: when the drop's drag entered the page.
    /// The page took the drop before the host hears of it, so a record of it is dated by the drag's
    /// entry, before the page's gesture. Nil in WebKit, where the drop's event is in dispatch.
    public internal(set) var droppedEnteredAt: Date?
    /// The native drop of the Chromium page's current drag (``PageChromiumEvent/dragEnded(dropped:)``):
    /// when it happened and the AppKit event in dispatch then. One use: the page's drop message
    /// takes it. Page script cannot make one.
    var chromiumDropConfirmed: (at: Date, event: NSEvent?)?
    /// While ``onFilesDropped`` runs for a Chromium page: the AppKit event that was in dispatch at
    /// the native drop (WebKit's drop has it in dispatch, as `NSApp.currentEvent`). A host checks
    /// that it is the person's before it treats the drop as their gesture. Nil in WebKit.
    public internal(set) var droppedEvent: NSEvent?
    /// While ``onFilesDropped`` runs for a Chromium page: its own window took the drop, so there is
    /// no drop event to check (``droppedEvent`` is nil). The host may record where the files are,
    /// but must not count it as the person's gesture.
    public internal(set) var droppedOnPageWindow = false
    /// Whether the drag of `urls` that entered the Chromium page is over natively: no mouse button
    /// is down and the drag pasteboard (written by the app the drag came from, never by page
    /// script) still holds every one of them. Tests replace it.
    var chromiumDragFinished: @MainActor ([URL]) -> Bool = { urls in
        guard NSEvent.pressedMouseButtons & 1 == 0 else { return false }
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let held = (NSPasteboard(name: .drag).readObjects(forClasses: [NSURL.self], options: options) as? [URL]) ?? []
        let paths = Set(held.map { ($0 as NSURL).filePathURL?.standardizedFileURL.path ?? $0.standardizedFileURL.path })
        return !urls.isEmpty && urls.allSatisfy { paths.contains($0.standardizedFileURL.path) }
    }
    /// When a real key or mouse event last reached the page (`systemUptime`; page script cannot set
    /// it), the event behind `PageCallContext.userGesture`. A host that grants one action per
    /// gesture (a file page's "Open <path>?" sheet) records the value it used.
    public var lastUserEventUptime: TimeInterval? {
        chromiumSession != nil ? chromiumUserEventUptime : _webView?.lastUserEventUptime
    }
    /// When a real key or mouse event last reached the Chromium page (``PageChromiumEvent/userInput(_:)``).
    var chromiumUserEventUptime: TimeInterval?

    /// Drops the recorded gesture: a host that moves this page to another owner (the bookmarks
    /// bar's page lent from one tab to the next) calls it, so no call in the new owner's page
    /// spends a gesture made in the old one.
    public func forgetUserActivation() {
        _webView?.forgetUserActivation()
        chromiumUserEventUptime = nil
    }
    /// The host's extra message handlers (``addMessageHandler(_:handler:)``), for a Chromium page.
    var chromiumMessageHandlers: [String: @MainActor (Any) -> Void] = [:]
    /// Runs before the host builds a Chromium page's right-click menu: a host whose menu depends on
    /// a report the page sends on `contextmenu` (the agent chat) waits for it here, since Chromium's
    /// menu request and the page's message arrive in either order. Nil builds the menu at once.
    public var chromiumMenuWait: (@MainActor () async -> Void)?
    /// The crash clock (tests set it).
    var now: () -> Date = { Date() }
    var crashReloads = PageCrashReloads()
    /// The clock of a held page's timed retry (``PageWebView/scheduleHeldCrashRetry()``; tests set it).
    var crashRetryClock: any Clock<Duration> = ContinuousClock()
    /// Whether a held page may load again now; nil reads ``isShownForHealth`` (tests set it).
    var isShownForCrashRetry: (@MainActor () -> Bool)?
    /// The held page's next timed retry; nil when none is pending.
    var heldCrashTimer: DemandTimer?
    /// Tries of the held page since its crashes last fell inside ``PageCrashReloads/limit``.
    var heldCrashRetries = 0
    /// The held page's backoff ended while it was hidden: it loads again when it shows.
    var heldCrashRetryWhenShown = false
    /// The page's process ended and its host holds it for the host's own answer: the crash notice and
    /// its Reload, or the host's automatic retry (the agent chat's ``reloadsAfterCrash`` false), or the
    /// notice after ``PageCrashReloads`` ran out. App health's repairs leave such a page alone: they
    /// reloaded it under the notice and reset its crash count, so a page that crashes as it loads
    /// loaded again every few minutes forever (hq#27887, class 2). Cleared by ``reloadAfterCrashes()``.
    public internal(set) var holdsCrash = false
    /// Whether the document an overlay served started (PageWebView+OverlayStart.swift), and the bound
    /// on its first word.
    var overlayStart = OverlayStartCheck()
    let overlayStartTimer = DemandTimer(owner: "page.overlay.start")
    /// Chromium ended under a host that shows the crash notice: the page reopens in WebKit only on
    /// the notice's Reload (``reloadAfterCrashes()``).
    var webKitLoadsOnReload = false
    /// App health's ``restartRenderer()`` ended the renderer: the end is a repair, not a crash, so
    /// the page reloads even under a host that shows the crash notice. Cleared by that reload.
    var rendererRestartPending = false
    let claimState = PageClaimState()

    public var pageID: String { descriptor.id }

    /// Nil when the page is missing from the resource bundle and no root is registered for it
    /// (``PageID/registerBundledRoot(_:for:)``).
    public convenience init?(descriptor: PageDescriptor, routes: [PageRoute], route: String? = nil,
                             documentAttributes: [String: String] = [:], options: PageEngineOptions = .standard,
                             surface: SurfaceKind? = nil, dynamicResources: (any PageDynamicResourceSource)? = nil,
                             overlayProcess: PageOverlayProcess? = nil) {
        guard let root = Self.servedRoot(for: descriptor) else { return nil }
        let hosting = PageWebView.chromiumHosting
        let decision = Self.engineDecision(for: descriptor, options: options, hosting: hosting)
        if decision.engine == .cef, let hosting {
            self.init(chromiumDescriptor: descriptor, root: root, routes: routes, route: route,
                      documentAttributes: documentAttributes, options: options, surface: surface,
                      dynamicResources: dynamicResources, hosting: hosting, overlayProcess: overlayProcess,
                      decision: decision)
            return
        }
        let handler = PageSchemeHandler(page: descriptor, root: root, dynamicSource: dynamicResources)
        let host = Self.hostConfiguration(handler: handler, documentAttributes: documentAttributes, options: options,
                                          overlayProcess: overlayProcess)
        self.init(descriptor: descriptor, configuration: host.configuration, inputReadiness: host.inputReadiness,
                  routes: routes, route: route, options: options, surface: surface,
                  dynamicResources: dynamicResources, pooled: false, load: true, overlayProcess: overlayProcess)
    }

    /// The root a page is served from without an explicit one: the DEBUG override, else this
    /// module's bundled directory, else the root registered for its id.
    nonisolated static func servedRoot(for descriptor: PageDescriptor) -> URL? {
        debugRoot(for: descriptor) ?? PageSchemeHandler.bundledRoot(for: descriptor) ?? PageID.bundledRoot(for: descriptor.id)
    }

    /// The script that sets `data-<name>` attributes on `<html>`; nil for none. Names keep only
    /// lowercase letters, digits and dashes; values are JSON string literals.
    ///
    /// WebKit runs a document-start script once `<html>` exists, but Chromium runs a new-document
    /// script (``PageChromiumDocumentScripts``) before the parser makes it, when
    /// `document.documentElement` is null: setting the attributes then threw, and a Chromium page
    /// (the agent chat by default) got none of them, so `data-needs-you="off"` never hid Needs you.
    /// Without `<html>` the script waits for it with a MutationObserver, whose callback runs before
    /// the page's first script.
    nonisolated static func attributesScript(_ attributes: [String: String]) -> String? {
        let safe = attributes.filter { name, _ in !name.isEmpty && name.allSatisfy { $0.isLowercase || $0.isNumber || $0 == "-" } }
        guard !safe.isEmpty else { return nil }
        let lines = safe.keys.sorted().map { name in
            "document.documentElement.setAttribute(\(JSONValue.string("data-" + name).compactText), \(JSONValue.string(safe[name] ?? "").compactText));"
        }
        return """
        (() => {
        const set = () => {
        \(lines.joined(separator: "\n"))
        };
        if (document.documentElement) { set(); return; }
        new MutationObserver((_, observer) => {
          if (!document.documentElement) return;
          observer.disconnect();
          set();
        }).observe(document, { childList: true });
        })();
        """
    }

    /// The DEBUG root override of a page (`CMUX_NEXT_PAGE_ROOT_cmux_history=/path`), else nil.
    nonisolated static func debugRoot(for descriptor: PageDescriptor) -> URL? {
        #if DEBUG
        let name = "CMUX_NEXT_PAGE_ROOT_" + descriptor.id.replacingOccurrences(of: ".", with: "_")
        return ProcessInfo.processInfo.environment[name].map { URL(fileURLWithPath: $0, isDirectory: true) }
        #else
        return nil
        #endif
    }

    /// Whether `descriptor` may be served from `root`: any root for an app page; for a first-party
    /// page only its bundled root or its DEBUG override, or in DEBUG a `testRoot`.
    nonisolated static func mayServe(_ descriptor: PageDescriptor, from root: URL, testRoot: Bool = false) -> Bool {
        guard PageID.isReserved(descriptor.id) else { return true }
        #if DEBUG
        if testRoot { return true }
        #endif
        let wanted = root.standardizedFileURL.resolvingSymlinksInPath().path
        let allowed = [PageSchemeHandler.bundledRoot(for: descriptor), PageID.bundledRoot(for: descriptor.id),
                       debugRoot(for: descriptor)].compactMap { $0 }
        return allowed.contains { $0.standardizedFileURL.resolvingSymlinksInPath().path == wanted }
    }

    /// `root` is the directory that holds the page's `index.html`. A first-party page (``PageID``)
    /// is served only from its bundled root, so nothing else can be served under a first-party
    /// origin; DEBUG builds may point one at another root (`CMUX_NEXT_PAGE_ROOT_<id>`, dots as
    /// underscores) for the page dev loop. Nil when that check fails.
    ///
    /// `documentAttributes` become `data-*` attributes of `<html>` before the page's code runs (the
    /// page's init: `["cloud-machines-layout": "cards"]` is `data-cloud-machines-layout`).
    ///
    /// `options` are engine options (``PageEngineOptions``); each engine maps the ones it has.
    /// `surface` is the initial ``themeSurface`` (the diff page passes `.diff`, so
    /// `appearance.surfaces.diff` reaches `--cmux-surface-background`); `dynamicResources` answers
    /// the descriptor's dynamic prefixes (a 404 without one).
    ///
    /// `testRoot` (DEBUG only; a Release build ignores it): `root` is a test's own fixture, served for a
    /// reserved page too. `swift test` links every test target into one process, so the page's registered
    /// root (``PageID/registerBundledRoot(_:for:)``, the first wins) may be another test's.
    ///
    /// `chromium` makes the page's Chromium view when the policy picks Chromium (the app's
    /// ``chromiumHosting`` by default; tests pass a fake).
    ///
    /// `overlayProcess`: a transparent overlay page's (``PageWebKitReason/transparentOverlay``) shared web
    /// content process, the app's one ``PageOverlayProcess``. Nil: the page gets its own process.
    public convenience init?(descriptor: PageDescriptor, root: URL, testRoot: Bool = false, routes: [PageRoute], route: String? = nil,
                             documentAttributes: [String: String] = [:], options: PageEngineOptions = .standard,
                             surface: SurfaceKind? = nil, dynamicResources: (any PageDynamicResourceSource)? = nil,
                             chromium: (any PageChromiumHosting)? = PageWebView.chromiumHosting,
                             overlayProcess: PageOverlayProcess? = nil) {
        guard Self.mayServe(descriptor, from: root, testRoot: testRoot) else { return nil }
        let decision = Self.engineDecision(for: descriptor, options: options, hosting: chromium)
        if decision.engine == .cef, let hosting = chromium {
            self.init(chromiumDescriptor: descriptor, root: root, routes: routes, route: route,
                      documentAttributes: documentAttributes, options: options, surface: surface,
                      dynamicResources: dynamicResources, hosting: hosting, overlayProcess: overlayProcess,
                      decision: decision)
            return
        }
        let host = Self.hostConfiguration(handler: PageSchemeHandler(page: descriptor, root: root,
                                                                       dynamicSource: dynamicResources),
                                          documentAttributes: documentAttributes, options: options,
                                          overlayProcess: overlayProcess)
        self.init(descriptor: descriptor, configuration: host.configuration, inputReadiness: host.inputReadiness,
                  routes: routes, route: route, options: options, surface: surface,
                  dynamicResources: dynamicResources, pooled: false, load: true, chromium: chromium,
                  overlayProcess: overlayProcess)
    }

    /// Chromium-first initializer: avoids allocating an unused hidden `PageWKWebView` and
    /// `WKWebViewConfiguration` on the main thread (~15 ms + window attach/detach commit) while
    /// keeping `webKitBlueprint` ready for instant lazy materialization on fallback.
    private init(chromiumDescriptor descriptor: PageDescriptor, root: URL, routes: [PageRoute], route: String?,
                 documentAttributes: [String: String], options: PageEngineOptions, surface: SurfaceKind?,
                 dynamicResources: (any PageDynamicResourceSource)?, hosting: any PageChromiumHosting,
                 overlayProcess: PageOverlayProcess?, decision: PageEngineDecision) {
        self.descriptor = descriptor
        engineOptions = options
        isPooled = false
        pooledOwner = nil
        themeSurface = surface
        self.dynamicResources = dynamicResources
        router = PageRouter(descriptor: descriptor, routes: routes)
        inputReadiness = PageInputReadiness()
        webKitBlueprint = WebKitBlueprint(root: root, documentAttributes: documentAttributes, overlayProcess: overlayProcess)
        storedDocumentAttributes = documentAttributes
        let target = PageScriptTarget(DeferredPageHostBridge())
        scriptTarget = target
        scripts = PageScriptPipeline { envelopeText in target.receive(envelopeText) }
        engineDecision = decision
        super.init(frame: .zero)
        fileChooser = Self.openPanel.map { PageOpenPanel(openPanel: $0) }
        finishCommonInit(route: route, healthFeed: hosting.healthFeed)
        startChromium(hosting: hosting)
    }

    init(descriptor: PageDescriptor, configuration: WKWebViewConfiguration,
         inputReadiness: PageInputReadiness, routes: [PageRoute], route: String?, options: PageEngineOptions,
         surface: SurfaceKind?, dynamicResources: (any PageDynamicResourceSource)?, pooled: Bool, load: Bool,
         chromium: (any PageChromiumHosting)? = PageWebView.chromiumHosting, overlayProcess: PageOverlayProcess? = nil) {
        self.descriptor = descriptor
        engineOptions = options
        isPooled = pooled
        pooledOwner = nil
        themeSurface = surface
        self.dynamicResources = dynamicResources
        router = PageRouter(descriptor: descriptor, routes: routes)
        self.inputReadiness = inputReadiness
        overlayProcess?.prepare(configuration)
        // webview-allow: the page host's WebKit engine; PageEnginePolicy picks it
        let madeWebView = PageWKWebView(frame: .zero, configuration: configuration)
        _webView = madeWebView
        overlayProcess?.joined(madeWebView)
        inputReadiness.attach(madeWebView)
        if options.keepsLoadedWeb { WebBundleServedViews.shared.keepLoadedTree(madeWebView) }
        let madeBridge = WebKitPageHostBridge(webView: madeWebView)
        webKitBridge = madeBridge
        let target = PageScriptTarget(madeBridge)
        scriptTarget = target
        scripts = PageScriptPipeline { envelopeText in target.receive(envelopeText) }
        let decision = Self.engineDecision(for: descriptor, options: options, hosting: chromium)
        engineDecision = pooled || !load ? decision.webKitOnly : decision
        super.init(frame: .zero)
        fileChooser = Self.openPanel.map { PageOpenPanel(openPanel: $0) }
        configureWebView(madeWebView, bridge: madeBridge, hidden: false)
        finishCommonInit(route: route, healthFeed: chromium?.healthFeed)
        installDocumentStartTheme()
        allowHealthInjection()
        guard load else { return }
        if engineDecision.engine == .cef, let hosting = chromium {
            startChromium(hosting: hosting)
        } else {
            #if DEBUG || CMUX_BENCH_HOOKS
            traceMark(.navigationStart)
            #endif
            madeWebView.load(URLRequest(url: descriptor.url(route: route)))
        }
    }

    private func finishCommonInit(route: String?, healthFeed: (any PageHealthFeed)?) {
        SystemScrollers.observe(self) { [weak self] _ in self?.applyTheme() } // theme carries data-scrollers
        observeStatusLook()
        wantsLayer = true
        setAccessibilityIdentifier("cmux.page.\(descriptor.id)")
        followsChatZoom = descriptor.followsChatZoom
        applyUIScale()
        observeUIScale()
        PageRegistry.add(self)
        let scripts = scripts
        router.send = { envelope in scripts.send(envelope) }
        router.sendWithDrop = { envelope, onDrop in scripts.send(envelope, onDrop: onDrop) }
        router.didClose = { [weak self] in
            scripts.reset()
            self?.popupHost?.hide()
            // The page that marked them is gone (closed or bound again): so is its glass.
            self?.applyHostGlass([])
        }
        // The window's title bar double-click action, for a title bar the page draws (DESKTOP-FEEL).
        router.titleBarDoubleClick = { [weak self] in WindowTitlebar.performDoubleClick(in: self?.window) }
        router.popup = { [weak self] op, params in self?.popup(op, params: params) ?? .object(["shown": .bool(false)]) }
        router.hostGlass = { [weak self] surfaces in self?.applyHostGlass(surfaces) }
        router.contextMenu = { [weak self] params in await self?.contextMenu(params) ?? .object(["picked": .null]) }
        router.userGestureEvent = { [weak self] in self?.recentUserGestureEvent() }
        self.healthFeed = healthFeed
        wireHealthOps()
        self.route = route.map { $0.hasPrefix("#") ? $0 : "#" + $0 }
    }

    /// The current document painted its first frame (``PagePaintProbe``, either engine).
    func notePainted() {
        #if DEBUG || CMUX_BENCH_HOOKS
        traceMark(.pagePainted)
        #endif
        paintedUptime = ProcessInfo.processInfo.systemUptime; drawn.painted()
        let waiters = paintWaiters
        paintWaiters = []
        waiters.forEach { $0() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // cx-t7hu: not an isolated deinit; its runtime hop traps when released inside an action's task-local scope.
    nonisolated deinit {
        guard Thread.isMainThread else { return } // main-proof: returns off the main thread
        MainActor.assumeIsolated {
            uiScaleObservation?.cancel()
            statusLookObservation?.cancel()
        }
    }

    /// The theme carries the static status look (`data-status-indicators`, cx-sya4n) and the sidebar
    /// cards' sizes (`--cmux-sidebar-card-*`): a change of the setting, of Reduce Motion or of the
    /// sidebar's density or text size pushes the theme again.
    func observeStatusLook() {
        statusLookObservation = Task { [weak self] in
            for await _ in ObservationStream({ (DesignSettings.shared.statusIndicator.animation, SidebarRowTokens.current.card) }) {
                guard let self else { return }
                self.applyTheme()
            }
        }.owned()
        // Reduce Motion is not observable through Observation.
        reduceMotionObservers = [
            MainActorObservation(NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, center: NSWorkspace.shared.notificationCenter) { [weak self] in
                self?.applyTheme()
            },
            MainActorObservation(Motion.reduceMotionDidChange) { [weak self] in
                self?.applyTheme()
            },
            // The master motion switch, a category switch or the speed: `data-cmux-motion` follows.
            MainActorObservation(Motion.speedDidChange) { [weak self] in
                self?.applyTheme()
            },
        ]
    }

    private func observeUIScale() {
        uiScaleObservation?.cancel()
        let chatZoom = followsChatZoom
        uiScaleObservation = Task { [weak self] in
            for await _ in ObservationStream({ (DesignSettings.shared.uiScale, Typography.pageScale, Typography.pageDensityScale, Typography.pageDensityTextScale, Typography.pageRowTextScale, chatZoom ? DesignSettings.shared.agentPaneZoom : 1, DesignSettings.shared.pageMetrics) }) {
                guard let self else { return }
                self.applyUIScale()
            }
        }.owned()
    }

    /// Page zoom follows `uiScale` times this page's additional zoom (and Agent Chat Zoom for a page that
    /// ``followsChatZoom``); the chrome multiplier remains
    /// a separate `--cmux-interface-scale` token.
    func applyUIScale() {
        let rendererScale = chromiumSession == nil ? "" : chromiumZoomScript
        evaluateInPage(rendererScale + DesignSettings.shared.interfaceScaleScript(pageZoom: pageZoom))
        _webView?.pageZoom = pageZoom
        chromiumSession?.page.setZoom(pageZoom)
        if loaded { glassFeed.refresh() } // the zoom moves the art's rect in CSS px
        onZoomChange?()
    }

    /// Marks a claimed pooled host as used by real input; health times only a `press` (#66860, ``PageChromiumEvent/userInput(_:press:)``).
    func noteTouch(press: Bool = false) {
        if countsTouches { touched = true }
        if press { healthFeed?.pageInput(self) }
    }

    nonisolated public override var isFlipped: Bool { true }

    public override var acceptsFirstResponder: Bool {
        chromiumSession == nil && webViewIfLoaded == nil && !storedRefusesKeyFocus
    }

    public override func layout() {
        super.layout()
        _webView?.frame = bounds; drawn.reconcile()
        offscreenParking?.notePageLayout() // a page out of sight laid out: counted where it waits
        // Window entry can precede the offscreen page's first nonempty frame under an alpha-zero workspace.
        setChromiumVisibility(true)
        if !nativeRects.isEmpty { applyNativeRects() } // the unflipped Chromium view's rects move with the height
        // Not while the claim is pending: a refused document reloads, and its paint would end the
        // pane's hold before the reloaded one drew (finishClaim runs the probe on acknowledgement).
        if repaintsAtNextLayout, !claimState.pending, window != nil, !bounds.isEmpty, !(superview is PageHostParking) {
            repaintsAtNextLayout = false
            evaluateInPage(PagePaintProbe.script)
        }
    }

    /// The fragment the host last asked the page to show (``open(route:)``), or the one the page
    /// showed when it moved from Chromium to WebKit (``reopenForLiveOverride(hosting:isCurrent:)``);
    /// the page may move on by itself (its own links and history).
    public internal(set) var route: String?

    /// Shows `route` (the URL fragment) in the page.
    public func open(route: String) {
        let fragment = route.hasPrefix("#") ? route : "#" + route
        self.route = fragment
        guard loaded else {
            // Chromium mode before its page exists: the page loads `route` when it starts.
            if engineDecision.engine == .cef, chromiumSession == nil { return }
            loadDocument(descriptor.url(route: fragment))
            return
        }
        evaluateInPage("window.location.hash = \(JSONValue.string(fragment).compactText);")
    }

    /// Sends a dispatcher command (`find` with optional `text`, `focusSearch`, `back`, `forward`,
    /// `reset`) on the page's command stream. False when no page code listens.
    @discardableResult
    public func send(command: String, arguments: [String: JSONValue] = [:]) -> Bool {
        let sent = router.publishCommand(command, arguments: arguments)
        // The page focuses its find field in its own turn: keys typed until then wait for that field.
        if sent, command == EditorPageCommand.find { inputReadiness.awaitFocus(on: "find") }
        inputReadiness.trace("command \(command) sent=\(sent)")
        return sent
    }

    /// The page's owner link (the daemon) went up or down; the page shows its disconnected state.
    public func setConnected(_ connected: Bool) {
        router.publishConnection(connected)
    }

    /// Reloads the page document (its subscriptions end with the old document).
    public func reload() {
        reloadPage()
    }

    /// Gives the page the keyboard focus.
    public func focusPage() {
        if let chromiumSession {
            chromiumSession.page.setFocused(true)
            return
        }
        if let webView = webViewIfLoaded {
            window?.makeFirstResponder(webView)
        } else {
            window?.makeFirstResponder(self)
        }
    }

    /// When the current document painted its first frame (``PagePaintProbe``), in
    /// `ProcessInfo.systemUptime` seconds; nil until it has.
    public internal(set) var paintedUptime: TimeInterval? {
        didSet {
            guard (oldValue == nil) != (paintedUptime == nil) else { return }
            // A new document draws again wherever it is; a page out of sight hides once it drew (AwayDrawing).
            if paintedUptime == nil { awayDrawing.drawnSize = nil; drawn.forget() }
            awayDrawing.resetUnpaintedBound()
            setChromiumVisibility(true)
        }
    }
    /// What lets the page draw while it lies out of sight (`PageWebView+AwayDrawing`); the size of the frame it shows.
    let awayDrawing = PageAwayDrawing(); public private(set) lazy var drawn = PageDrawnSize(self)
    /// Its owner holds it outside the window until it drew where it will show (a moved chat,
    /// `AgentPaneView.holdsPageAway`): out of sight, it keeps drawing until then.
    public var drawsWhileAway = false {
        didSet { if drawsWhileAway != oldValue { setChromiumVisibility(true) } }
    }
    /// It shows what must never leave the screen (a revealed password): page probes (`debug.page` query,
    /// snapshot, call and list) never reach it, as screen capture never does, and no Web Inspector attaches
    /// to it (one reads the DOM and calls the page's bridge).
    public var refusesProbes = false {
        didSet { _webView?.isInspectable = !refusesProbes }
    }
    public var hasPainted: Bool { paintedUptime != nil }
    /// Callbacks for the current document's first frame (`whenPainted`).
    var paintWaiters: [() -> Void] = []
    /// A claimed spare painted while parked at its window's full size: it counts as painted again
    /// only once it drew at its own size (``claimDocument(documentAttributes:)``, ``layout()``).
    var repaintsAtNextLayout = false

    func receive(_ message: PageHostMessage) async -> Any? {
        guard PageHostTrust.isTrusted(message, page: descriptor) else {
            logger.error("page \(self.descriptor.id, privacy: .public) message from an untrusted frame refused: main=\(message.isMainFrame, privacy: .public)")
            return nil
        }
        // A Chromium envelope arrives converted off the main actor. A WebKit one is converted here: `handle` must
        // start in the order the page posted, and `message.body` is a non-Sendable WebKit object graph.
        guard let body = message.json ?? JSONValue(foundation: message.body) else { return nil }
        overlayStartSpoke()
        let started = ProcessInfo.processInfo.systemUptime
        let reply = await router.handle(body)
        let handled = ProcessInfo.processInfo.systemUptime
        defer { Self.noteSlowReply(body, page: descriptor.id, started: started, handled: handled, logger: logger) }
        // The reply reaches the page after the events sent before it and before the events sent
        // after it (a subscribe's reply names the sub its first events use). A gate holds the
        // script FIFO here while those earlier events drain and a large reply converts off main.
        let large = !reply.isNull && !reply.fits(PageScriptPipeline.inlineBudget)
        let gate = scripts.gate(always: large)
        defer { gate?.open() }
        await gate?.reached()
        if reply.isNull { return nil }
        guard large else { return reply.foundationObject }
        return await PageReplyObject.convert(reply).object
    }

    /// A page message whose reply took over a second: its op, the router's time and the time the
    /// reply then waited for the page's script FIFO (a reply the page never gets looks the same
    /// from the page as a call the host never answered).
    private static func noteSlowReply(_ body: JSONValue, page: String, started: TimeInterval, handled: TimeInterval, logger: Logger) {
        let done = ProcessInfo.processInfo.systemUptime
        guard done - started > 1 else { return }
        let op = body["op"]?.stringValue ?? body["t"]?.stringValue ?? "?"
        logger.info("page \(page, privacy: .public) \(op, privacy: .public): handled in \(Int((handled - started) * 1000)) ms, replied after \(Int((done - started) * 1000)) ms")
    }

    // MARK: Theme

    // The page's colors follow this view's theme scope (room, workspace), resolved in the hooks
    // that run again on every theme change.
    nonisolated public override var wantsUpdateLayer: Bool { true }

    public override func updateLayer() {
        layer?.backgroundColor = nil
        applyTheme()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if chromiumSession != nil { evaluateInPage(chromiumZoomScript) }
        // Its tab or window closed: the page's popup ends with it.
        if window == nil { popupHost?.dismiss() }
        setChromiumVisibility(true); drawn.reconcile()
        let visible = window != nil && !isHiddenOrHasHiddenAncestor && !isDrawnAway
        if !visible { chromiumSession?.questionKeys?.invalidate() }
        onVisibilityChanged?(visible)
        healthFeed?.pageVisibilityChanged(self)
        applyTheme()
        windowDidChangeChrome()
        if shouldFocusOnAttach, window != nil {
            shouldFocusOnAttach = false
            focusPage()
        }
        retryHeldCrashIfShown()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if chromiumSession != nil { evaluateInPage(chromiumZoomScript) }
    }

    /// Another tab took the pane: the page's popup ends.
    public override func viewDidHide() {
        super.viewDidHide()
        chromiumSession?.questionKeys?.invalidate()
        popupHost?.dismiss()
        setChromiumVisibility(false)
        onVisibilityChanged?(false)
        healthFeed?.pageVisibilityChanged(self)
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        let visible = window != nil && !isHiddenOrHasHiddenAncestor && !isDrawnAway
        setChromiumVisibility(true); drawn.reconcile()
        onVisibilityChanged?(visible)
        healthFeed?.pageVisibilityChanged(self)
        applyTheme()
        retryHeldCrashIfShown()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    public override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        themeFollower.rebind(); if superview != nil { applyTheme() }
        let visible = superview != nil && window != nil && !isHiddenOrHasHiddenAncestor && !isDrawnAway
        if !visible { chromiumSession?.questionKeys?.invalidate() }
        onVisibilityChanged?(visible)
        healthFeed?.pageVisibilityChanged(self)
    }

    func applyTheme(force: Bool = false) {
        themeFollower.rebind(); refreshDocumentStartTheme()
        guard loaded else { return }
        let theme = currentTheme()
        if force || theme.payloadJSON != appliedTheme {
            appliedTheme = theme.payloadJSON
            evaluateInPage(theme.applyScript)
        }
        // After the theme, which sets `data-glass`; a forced push is a new document, which has no still yet.
        glassFeed.refresh(newDocument: force)
        hostGlassLayer?.applyTheme()
    }

    /// The page theme from this view's scope and ``themeSurface``: the surface's override (from
    /// `backgrounds`, the app's) replaces the page background; nil keeps the scope's own.
    /// Built in this view's scope (`performWithTheme`): whether the window is see-through here
    /// comes from that scope's picture and tint, not the app's. Built outside it, a workspace's
    /// picture over an opaque theme painted the page solid, a black chat over the wallpaper (#28867).
    func currentTheme(backgrounds: SurfaceBackgrounds = ThemeScope.app.surfaceBackgrounds) -> WebTheme {
        performWithTheme {
            // The app's Reduce Transparency state (the system setting unless Debug or a test pins it),
            // as the window, pane and terminal backdrops read it.
            WebTheme(themeTokens, reduceTransparency: ReduceTransparency.shared.isEnabled,
                     surface: themeSurface ?? .internalPage, backgrounds: backgrounds)
        }
    }

    // MARK: WKNavigationDelegate

    public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        let url = action.request.url
        switch PageNavigation.policy(for: url, page: descriptor, userClicked: action.navigationType == .linkActivated,
                                     mainFrame: action.targetFrame?.isMainFrame ?? true,
                                     targetFrameURL: action.targetFrameURL,
                                     sourceFrameURL: action.sourceFrameURL, hook: onNavigate) {
        case .allow:
            return .allow
        case .openExternal:
            // A page whose host routes nothing itself (Settings, What's New, Cloud, Keybindings...)
            // opens the link through the shared rule; Shift-Command asks for the other browser.
            // A middle click reads as Command (``LinkRouter/clickFlags(_:button:)``): Command alone opens the tab in the background.
            let flags = LinkRouter.clickFlags(action.modifierFlags, button: action.buttonNumber)
            externalLinkModifiers = flags
            if let url {
                if let onOpenExternal { onOpenExternal(url) } else { LinkRouter.shared.open(url, modifiers: flags, from: self) }
            }
            return .cancel
        case .cancel:
            return .cancel
        }
    }

}
