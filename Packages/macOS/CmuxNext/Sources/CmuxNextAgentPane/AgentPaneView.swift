public import AppKit
import CmuxNextCompat
import struct CmuxNextControl.LaunchPriorChat
public import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextDictation
import CmuxNextErrorJournal
public import CmuxNextPages
public import CmuxNextSettings
import CmuxNextWakeups
import Observation
import os
public import WebKit

/// Hosts the React agent pane (`Resources/agent-pane/index.html`, built by
/// `scripts/cmux-next/build-agent-pane-web.sh`) in a WKWebView. The model's
/// ``AgentPaneTransport`` owns the acpmux socket and relays its frames to the
/// page (the page never holds an endpoint or a token); this view answers
/// host requests, keeps the page on its source, and applies the theme
/// of the scope it sits in (window, workspace), re-applied whenever that
/// scope repaints.
public final class AgentPaneView: NSView {
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-pane.webview")
    public let model: AgentPaneModel
    /// The web view this pane draws in: its own WebKit view (legacy host) or the page host's page.
    private enum WebHost {
        case own(WKWebView)
        case page(PageWebView)
    }
    private let webHost: WebHost
    private var ownWebView: WKWebView? {
        if case .own(let webView) = webHost { return webView }
        return nil
    }
    /// The underlying WebKit view if owned directly (legacy host) or already materialized by `page`.
    /// Nil on healthy Chromium page-host views, avoiding eager `WKWebView` construction.
    public var webKitViewIfLoaded: WKWebView? { ownWebView ?? page?.webKitViewIfLoaded }
    /// The underlying WebKit view; on Chromium page-host views this materializes WebKit lazily
    /// only if a caller explicitly accesses it.
    public var webView: WKWebView {
        switch webHost {
        case .own(let webView): webView
        case .page(let page): page.webKitView
        }
    }
    /// Opens a link the user clicked in the transcript with the click's `modifiers`: the shared
    /// link rule (``LinkRouter``, `browser.openLinksInCmuxBrowser`; Shift-Command the other target,
    /// Command alone a background tab), from the pane that shows this chat (set in `init`; never
    /// the focused pane).
    public var openURL: (_ url: URL, _ modifiers: NSEvent.ModifierFlags) -> Void = AgentPaneView.routedOpenURL
    static let routedOpenURL: (URL, NSEvent.ModifierFlags) -> Void = {
        LinkRouter.shared.open($0, otherTarget: LinkRouter.isOtherTarget($1), background: LinkRouter.opensInBackground($1))
    }

    public let source: AgentPaneSource
    public var customization = AgentPaneCustomization() { didSet { if customization != oldValue { applyCustomization() } } }
    public var shortcuts = AgentPaneShortcuts() { didSet { if shortcuts != oldValue { applyShortcuts() } } }
    public var previewFeatures = false { didSet { if previewFeatures != oldValue { applyPreviewFeatures() } } }
    public var liveTree = false { didSet { if liveTree != oldValue { applyLiveTree() } } }
    /// The newest device chats for the New Tab cards.
    public var deviceChats: [AgentPaneDeviceChat] = [] { didSet { if deviceChats != oldValue { AgentPaneDeviceChat.owe(to: self) } } }
    /// App-wide state pushes held to one per turn, and while nobody sees the pane (``AgentPaneShownPushes``).
    let shownPushes = AgentPaneShownPushes()
    /// The newest recently closed items for the New Tab page's Recently Closed section.
    public var recentlyClosed: AgentPaneClosedList = .empty { didSet { if recentlyClosed != oldValue { AgentPaneClosedItem.owe(to: self) } } }
    public var editedFiles = AgentPaneEditedFilesSetting.fallback {
        didSet { if editedFiles != oldValue { applyEditedFiles() } }
    }
    private let navigation = AgentPaneNavigation()
    let dictation: AgentPaneDictation
    /// Where the Dictation key and Edit ▸ Start Dictation go from this pane (AgentPaneView+DictationKey).
    var dictationKey = AgentPaneDictationKey()
    /// Shown when the page's web content kept ending (``AgentPageCrashRetry`` gave up retrying).
    var crashNotice: NSView?
    /// The page crashed and the notice waits for the person's Reload (nothing rebuilds it meanwhile).
    public var showsCrashNotice: Bool { crashNotice != nil }
    /// The last WebContent pid seen at a finished load (old host): WebKit may report 0 for a
    /// process that already ended.
    var knownWebContentPid: Int32 = 0
    /// Reloads the person asked for with a crash notice's Reload (this pane's or a sibling's).
    var crashReloadCount = 0
    /// The automatic retries after the page's web content ended.
    let crashRetry = AgentPageCrashRetry()
    /// The person's reload in flight (``reloadForPerson()``): a repeat while it saves joins it, and the pane's close cancels it.
    var personReload: Task<Void, Never>?
    /// The rect the window's toasts last heard this pane avoids, window coordinates (AgentPaneView+ToastAvoidance.swift).
    var lastToastAvoidance: NSRect = .zero
    /// The window that rect was in: a move to another window at the same frame is a move too.
    weak var lastToastAvoidanceWindow: NSWindow?
    /// The page ends of the app's agent panes, grouped by the termination that ended them.
    let terminations: AgentPageTerminations
    /// The app's flicker ring file (``AgentPageFlickerLog``, made by the composition root); nil writes nothing (tests).
    let flickerLog: AgentPageFlickerLog?
    /// Where a page's text input losing the keyboard with no key or click is recorded (the app's focus log).
    public typealias PageFocusLoss = @MainActor (_ window: NSWindow?, _ detail: String) -> Void
    /// The app's focus log for this page's `focus-lost` events (``AgentPaneShared/focusLoss``); nil records none.
    public var onPageFocusLost: PageFocusLoss?
    /// Draws this chat's last page (its saved or held frame, or the New Tab frame) under it in its pane, when a hold gave up on
    /// it before it painted (``standInUntilPainted()``) or a New Tab page has a new size unpainted; true when one shows; set by its pane.
    public var drawsLastPage: (() -> Bool)? { didSet { redraw.paneWired(self) } }
    /// The line that says the chat runs on another cmux install's acpmux (cx-fcaq).
    var otherInstallNotice: AgentPaneNotice?
    /// `agent.chat.drive` runs whose hover this page may still hold: told when the tab closes and when
    /// the view changes windows, each removed once its release went in (``DriveRelease``).
    var heldDrives: [ObjectIdentifier: DriveRelease] = [:]
    /// The pane's daemon is another cmux install's (cx-fcaq); the line shows only while a request waits.
    var runsOnOtherInstall = false
    /// "Remote approvals are off" (cx-0q7o), and the restart the chat's machine offers.
    var remoteApprovalsNotice: AgentPaneNotice?
    /// "The Cloud chat ended" on a Mac tab whose Cloud chat went (``showCloudChatEnded(machine:promptBack:)``, cmux#55066).
    var cloudChatEndedNotice: AgentPaneNotice?
    /// A credential refusal for this chat, with the Settings action supplied by the app.
    var modelConnectionNotice: AgentPaneNotice?
    var remoteApprovals: AgentPaneRemoteApprovals?
    /// Why the notice says a peer of this Mac's daemon did not count this Mac's allow (peer-route
    /// approvals); nil for no notice or another one.
    var peerApprovalsReason: AgentPanePeerApprovals?
    /// Owns the inspector export panel and its in-flight state.
    let savePanel = AgentPaneSavePanel()
    /// The app's made-ahead open panel (Add Files, Attach, a page's file input); nil: no file picker (tests).
    private let openPanel: MadeAheadOpenPanel?
    /// The app's table of processes that post input (`AppServices.personInput.sources`): whether a key or click
    /// is the person's (``AgentPanePersonInput``) is read from it, never by a system call per event.
    let eventSources: EventSourceProcesses
    /// The page's file chooser over ``openPanel`` (the web view holds its UI delegate weakly).
    let fileChooser: PageOpenPanel?
    /// On the shared page host (`cmux-page://cmux.agent/`, the `agent.pageHost` tunable): the page
    /// view and the provider that answers its calls and carries the host's pushes. Nil on the old
    /// host (`cmux-agent://pane`, deleted with P5 of the agent pane move).
    let page: PageWebView?
    let pageEvents: AgentPageProvider?
    /// The page's generated resources (its media, its chat's drawn copy); nil on the old host.
    private var pageResources: AgentPageResources?
    /// Whether the page can take typing yet (the key dispatcher queues keys until then).
    public let inputReadiness: PageInputReadiness
    /// The text of held keys on its way into the page while the app is not active (``typeHeldText(of:appIsActive:)``), in order.
    var heldKeyTyping: Task<Void, Never>?
    /// Re-pushes the theme when ui.animationSpeed or Reduce Motion changes, so the
    /// page's `--agent-motion-*` fades follow them (AgentPaneTheme.values).
    private var motionObservation: Task<Void, Never>?, iconFamilyObservation: Task<Void, Never>?
    /// The theme last pushed to the page (I5: a push only when it changed since then; a page load
    /// pushes again with `force`, a page-host replay or a crash forgets it).
    var deliveredThemeEvent: AgentPageEvent?
    var deliveredThemeScript: String?
    /// Pushes every color change of this view's scope to the page, shown or hidden, so a page
    /// shown after a change paints its first frame in the new colors (cx-8w027.12).
    private lazy var themeFollower = ThemeFollower(self) { [weak self] in self?.applyTheme() }
    /// The wallpaper still the old host's page lenses (the page host's ``PageWebView`` has its own).
    private lazy var glassFeed = GlassBackdropFeed(host: webView, zoom: { [weak self] in
        guard let webView = self?.webView else { return 1 }
        return webView.pageZoom * webView.magnification
    }) { [weak self] in
        self?.evaluateScript($0)
    }
    private var uiScaleObservation: Task<Void, Never>?
    /// Hands the old host's document `app.language` on every change (``observeLanguage()``).
    var languageObservation: Task<Void, Never>?
    /// Tells the page each time this app's acpmux answers a lookup (``observeAcpmuxAnswers()``).
    var acpmuxAnswerObservation: Task<Void, Never>?
    /// The indicator while Computer use can act as me is on; it has no pill until the grant is on (``showActAsMe(_:)``).
    let actAsMePill = AgentPaneActAsMePill()
    public var zoom: Double = 1 {
        didSet { guard zoom != oldValue else { return }; applyZoom() }
    }
    private var reduceMotionObserver: MainActorObservation?
    private var reduceMotionOverrideObserver: MainActorObservation?
    /// The app finished a GitHub install (``CloudGitHubChanges``): the folder menu reads GitHub again.
    var gitHubChangeObservation: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    /// Records the user's real key and mouse events in this pane (``AgentPaneUserGestures``).
    private var gestureMonitor: Any?
    var transportPacer: AgentPaneFramePacer?
    /// The frame pacer's state, and the transport's delivery counts (`debug.agent_pane pacer`).
    public var debugPacerState: [String: Any] {
        var state: [String: Any] = transportPacer?.debugState ?? [:]
        state["calls"] = transportPacer?.calls ?? -1
        state["usesPageHost"] = pageEvents != nil
        if let pageEvents { state["provider"] = pageEvents.debugState }
        state["blank_recovery"] = documentCover.report // ``AgentPaneDocumentCover``'s detector
        return state
    }
    struct QuestionKeyBinding: Equatable {
        let connection: Int
        let session: String
        let contexts: [String: AcpmuxDecisionContexts.Context]
    }
    var questionKeyBinding: QuestionKeyBinding?
    /// Transparent pass-through anchor positioned over a clicked New Tab omnibar button for native menus.
    var toolbarMenuAnchor: NSView?
    /// Presents and toggles native menus for the New Tab omnibar's trailing buttons.
    let toolbarMenuPresenter = AgentPaneNewTabToolbarPresenter()
    /// The page's menu shown past the window's edge (AgentPaneView+Popup).
    var popupHostStorage: WebPopupHost?
    var projectPaletteID: String?
    /// The app supplies its shared command palette for this pane's Add project flow.
    public var onProjectPaletteRequest: (@MainActor (AgentProjectPaletteRequest) -> Bool)?
    /// This pane laid out again while its project palette is open: the palette, centered on the pane, follows it.
    public var onProjectPaletteLayout: (@MainActor () -> Void)?
    /// The message and the selected transcript text the page reported under the pointer for the
    /// next context menu, and where the menu's copies go (tests record them instead).
    var messageMenuTarget: AgentPaneMessageTarget?
    var menuSelection: String?
    /// Pairs a Chromium page's right-click with the page's report for it.
    let menuReports = AgentPaneMenuReportWait()
    var copyText: @MainActor (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    /// Bounded reports from the app-owned webview UI picker.
    /// Receives a bounded element report while the debug UI pointer is active.
    public var uiPointerReport: (@MainActor (JSONValue) -> Void)?
    /// Told the ids of browser picks (``AgentPaneDesignSelection``) that left this chat's composer,
    /// removed or sent, so the browser takes their pins off its page.
    public var designSelectionReleased: (@MainActor ([String]) -> Void)?
    /// Where (screen points) and when (system uptime) this page's context menu last opened:
    /// Inspect Element starts the picker there, with no app-wide right-click monitor.
    public internal(set) var lastContextMenu: (point: NSPoint, uptime: TimeInterval)?
    /// The pane's first frame until its page paints (`AgentPaneView+Loading`).
    public let loadingView = AgentPaneLoadingView()
    /// The page's last frame over each later document until it paints (`AgentPaneView+DocumentCover`).
    public let documentCover = AgentPaneDocumentCover()
    /// The chat's own ground under its page, from the turn the pane is made (``AgentPaneGround``).
    let ground = AgentPaneGround()
    /// The page lies outside the window until it draws the chat a tab adopted it for
    /// (`AgentPaneView+SessionAdopt`): a Chromium page draws in its own window, over any cover.
    /// Held away, the page keeps drawing there until it shows (``PageWebView/drawsWhileAway``).
    var holdsPageAway = false {
        didSet { page?.drawsWhileAway = holdsPageAway }
    }
    /// The picture of the chat held over its page while the page reloads in place (`AgentPaneView+ReloadCover`).
    var reloadCover: AgentPaneReloadCover?
    /// A paint hold has the page drawn outside the window until the hold ends (``drawUnseenForPaintHold()``).
    var drawsUnseenForHold = false
    /// A Chromium page moved here waits for its first layout in a window (`AgentPaneView+MoveCover`).
    var chromiumMove: ChromiumMove?
    /// The wait of a moved page held outside the window (`AgentPaneView+MoveCover`); nil when none is held.
    var chromiumMoveWait: ChromiumMoveWait?
    /// What waits for a moved Chromium page to show (``whenMovedPageShows(_:)``): a pane's paint hold.
    var movedPageWaiters: [() -> Void] = []
    public private(set) lazy var redraw = page.map { AgentPageRedraw(page: $0) } ?? AgentPageRedraw(webView: webView) // a chat shown again draws first
    public private(set) lazy var topBar = AgentPaneTopBar(pane: self) // the App's omnibar row over a New Tab page (cx-e2aa)
    /// The process pool every agent page shares (R81: fonts are listed once per pool).
    static let processPool = WKProcessPool()
    /// The web content process groups of the agent pages in ``processPool`` (8 pages per process).
    static let processGroups = WebProcessGroups()

    /// The bundled page, nil when it is missing (a broken build).
    public static var bundledPage: URL? {
        Bundle.module.url(forResource: "index", withExtension: "html", subdirectory: "agent-pane")
    }

    /// Makes a pane and starts loading its page.
    ///
    /// Nil when `source` is nil and the bundled page is missing.
    ///
    /// - Parameters:
    ///   - model: Answers the page's host requests.
    ///   - source: The page to load; nil loads ``bundledPage``.
    ///   - renderRate: How fast the page renders. Adaptive starts at the
    ///     display's full rate and caps it while scrolls miss frames, as they
    ///     do on a loaded machine (#16471).
    ///   - pageHost: Host the page on the shared page host (``PageWebView``) instead of this
    ///     view's own WebKit host. Only a bundled page can move; a dev-server page stays.
    ///   - testRoot: The bundled page is a test's own fixture, which the page host serves (DEBUG only; ``PageWebView``).
    ///   - chromium: Makes the page host's Chromium view when the chat shows in Chromium (the app's
    ///     ``PageWebView/chromiumHosting`` by default; tests pass a fake).
    ///   - terminations: The record of agent page ends (``AgentPageTerminations``), shared by the
    ///     panes so one Reload reaches every chat that ended with it; nil: ``processGroups``' (tests pass their own).
    ///   - openPanel: The app's made-ahead open panel (`AppServices.openPanel`) for Add Files, Attach and a page's
    ///     file input, warmed when the pane reaches a window; nil (tests) shows no file picker and warms none.
    ///   - eventSources: The app's table of processes that post input (`AppServices.personInput.sources`); tests get their own.
    ///   - flickerLog: The app's flicker ring file (``AgentPaneShared/flickerLog``); nil (tests) writes none.
    public init?(model: AgentPaneModel, source: AgentPaneSource? = nil, renderRate: AgentPaneRenderRate = .capped,
                 pageHost: Bool = false, testRoot: Bool = false, chromium: (any PageChromiumHosting)? = PageWebView.chromiumHosting,
                 panelProvider: (any PageProvider)? = nil,
                 openPanel: MadeAheadOpenPanel? = nil, terminations: AgentPageTerminations? = nil,
                 eventSources: EventSourceProcesses = EventSourceProcesses(), flickerLog: AgentPageFlickerLog? = nil) {
        self.terminations = terminations ?? Self.processGroups.terminations
        self.flickerLog = flickerLog
        guard let source = source ?? Self.bundledPage.map({ AgentPaneSource.bundled($0) }) else { return nil }
        self.openPanel = openPanel
        self.eventSources = eventSources
        fileChooser = openPanel.map { PageOpenPanel(openPanel: $0) }
        self.model = model
        self.source = source
        self.renderRate = renderRate
        Self.warmupNoLongerNeeded = true
        let madeOwnWebView: WKWebView?
        if pageHost, case .bundled(let index) = source {
            let provider = AgentPageProvider { [weak model] _ in model }
            // Needs you reads the pane's own acpmux (a Chief chat's is the Chief home's), never another.
            provider.pendingAsksSocket = { [weak model] in model?.pendingAsksSocket }
            provider.tailHost = model.host
            provider.tabKey = { [weak model] in model?.tabKey() }
            // A chat's drawn copy is kept only outside incognito (``AgentPaneChatSnapshots``).
            let keepsSnapshots = { @MainActor [weak model] in model?.sendIsIncognito.map { !$0() } ?? false }
            provider.keepsChatSnapshots = keepsSnapshots
            // A page that opens on a subagent draws none of its chat's copy or kept tail: those are the
            // chat's view (its hat, its rail, its rows at another width). The loading state covers the
            // pane until the page draws the subagent.
            let servesChatCopy = { @MainActor [weak model] in model.map { !$0.opensOnSubagent } == true && keepsSnapshots() }
            let resources = AgentPageResources(session: { [weak model] in model?.sessionId }, allowed: servesChatCopy)
            pageResources = resources
            guard let page = AgentPanePageHost.makePage(root: index.deletingLastPathComponent(), testRoot: testRoot, provider: provider, renderRate: renderRate,
                                                                 chromium: chromium, panelProvider: panelProvider, resources: resources, chatModel: model)
            else { return nil }
            self.page = page
            pageEvents = provider
            model.mediaOrigin = AgentPaneMediaGrants.pageOrigin
            madeOwnWebView = nil
            webHost = .page(page)
            inputReadiness = page.inputReadiness
            dictation = AgentPaneDictation(send: { [weak provider] update in
                if let event = AgentPageEvent.dictation(update), provider?.publish(event) == false {
                    // The page host reports bounded replay backpressure; reconnecting the acpmux
                    // transport resyncs the chat while the provider's replay state restores chrome.
                    if let connection = model.transport.connection { model.transport.close(connection: connection) }
                }
            })
        } else {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = AgentPaneView.sharedDataStore
            // One process pool for every agent page: a fresh pool per page made WebKit list the
            // user-installed fonts again for each new page (registerUserInstalledFonts, about
            // 25 ms of the 30 ms main-thread page build, R81 trace); a shared pool lists them once.
            configuration.processPool = Self.processPool
            if renderRate != .capped {
                WebKitRenderRate.apply(fullRate: true, to: configuration.preferences)
            }
            source.register(on: configuration)
            // The shared web theme (`window.cmuxTheme`, `--cmux-*`): the page
            // background is the one surface token, or clear over a see-through
            // window (plans/cmux-next/windows.md).
            WebTheme.installUserScripts(on: configuration.userContentController)
            if let script = AgentPaneTunables.pageDocument.script {
                configuration.userContentController.addUserScript(
                    WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            }
            // Console errors, uncaught errors and rejections go to the error journal (`cmux errors`).
            ConsoleErrorCapture(page: "agent-pane").install(in: configuration.userContentController)
            inputReadiness = PageInputReadiness(configuration: configuration)
            // Pages share web content processes, 8 per process (WebProcessGroups): a process per
            // page made 55 tabs cost 54 processes and 4 GB (plans/cmux-next/sequoia-lag.md).
            // webview-allow: the old agent host (agent.pageHost off, or a dev-server page); the page host picks the engine otherwise
            let legacyWebView = Self.processGroups.webView(for: configuration) { AgentPaneWKWebView(frame: .zero, configuration: $0) }
            #if DEBUG || CMUX_BENCH_HOOKS
            // Automation launches (capture slots) keep a covered window's page drawing, as
            // PageWebView does: WebKit hid the covered New Tab page, so it never drew (cx-zjtn.6).
            if PageWebView.rendersWhenCovered(ProcessInfo.processInfo.environment) { PageWebView.keepRenderingWhenCovered(legacyWebView) }
            #endif
            page = nil
            pageEvents = nil
            madeOwnWebView = legacyWebView
            webHost = .own(legacyWebView)
            dictation = AgentPaneDictation(evaluate: { [weak legacyWebView] script in legacyWebView?.evaluateJavaScript(script, completionHandler: nil) })
        }
        super.init(frame: .zero)
        if let legacyWebView = madeOwnWebView {
            WebBundleServedViews.shared.coverReloads(of: legacyWebView, with: self) // a web update swaps in under a picture
        } else if let wk = page?.webKitViewIfLoaded {
            WebBundleServedViews.shared.coverReloads(of: wk, with: self)
        }
        pageEvents?.onUiPointerReport = { [weak self] value in self?.uiPointerReport?(value) }
        pageEvents?.onDesignSelectionReleased = { [weak self] ids in self?.designSelectionReleased?(ids) }
        pageEvents?.onHandshake = { [weak self] in self?.dismissProjectPalette() }
        pageEvents?.onProjectPalette = { [weak self] method, params, person in
            self?.projectPalette(method, params: params, person: person) ?? .object(["shown": .bool(false)])
        }
        pageEvents?.onFlicker = { [weak self] params in self?.recordPageFlicker(params) }
        pageResources?.themeKey = { [weak self] in
            guard let self else { return nil }
            return self.performWithTheme { AgentPageEvent.theme(self.themeTokens, surface: self.surfaceKind)?.value["key"]?.stringValue }
        }
        pageResources?.agentTheme = { [weak self] in
            guard let self else { return nil }
            return self.performWithTheme { AgentPageEvent.theme(self.themeTokens, surface: self.surfaceKind)?.value["agent"] }
        }
        model.tabRow.supportsNativeTools = pageEvents != nil
        model.onTabRowToolInvoked = { [weak self] id, menuItemID in
            self?.invokeTabRowTool(id, menuItemID: menuItemID)
        }
        model.onCustomizationsMenuRequested = { [weak self] point in self?.popCustomizationsMenu(at: point) ?? false }
        model.onNewTabToolbarMenuRect = { [weak self] button, rect in self?.presentNewTabToolbarMenu(button, rect: rect) ?? false }
        model.onTabRowToolMenuRequested = { [weak self] id, menuItemID in
            self?.onNativeToolMenuRequested?(id, menuItemID)
        }
        openURL = { [weak self] url, modifiers in
            if let self { LinkRouter.shared.open(url, modifiers: modifiers, from: self) } else { Self.routedOpenURL(url, modifiers) }
        }
        if let legacyWebView = madeOwnWebView {
            inputReadiness.attach(legacyWebView)
        }
        flickerLog?.watchWindows()
        if let ended = model.seed?.cloudChatEnded { showCloudChatEnded(machine: ended.machine, promptBack: ended.promptBack) }
        if let page {
            attachPage(page)
        } else if let legacyWebView = madeOwnWebView {
            legacyWebView.configuration.userContentController.addScriptMessageHandler(
                AgentPaneBridge(view: self), contentWorld: .page, name: AgentPaneRequest.handlerName
            )
        }
        applyZoom()
        SystemScrollers.observe(self) { [weak self] _ in self?.applyTheme() } // theme carries data-scrollers
        if let legacyWebView = madeOwnWebView {
            legacyWebView.autoresizingMask = [.width, .height]
            legacyWebView.allowsBackForwardNavigationGestures = false
            legacyWebView.allowsLinkPreview = false
            // The page paints its own background with the theme's opacity;
            // WebKit's opaque backing would hide a translucent window's backdrop.
            // macOS has no public switch, so this uses WebKit's
            // `_setDrawsBackground:` SPI through checked KVC (as `WebKitTab`
            // does); without it the pane keeps WebKit's backing.
            CheckedKVC.set("drawsBackground", to: false, on: legacyWebView); legacyWebView.underPageBackgroundColor = .clear
            // Web Inspector and profiling for the pane in every build (Inspect Element, Cmd-Opt-I).
            legacyWebView.isInspectable = true
        }
        model.onSaveFile = { [weak self] save in try await self?.savePanel.save(save, window: self?.window) ?? false }
        model.onChooseFiles = { [weak self] in
            guard let self, let openPanel else { return [] }
            return await AgentPaneFilePicker(openPanel: openPanel).pick(window: window)
        }
        model.onChooseAttachments = { [weak self] in
            guard let self, let openPanel else { return [] }
            return await AgentPaneFilePicker(openPanel: openPanel).pickAttachments(window: window)
        }
        model.onFramePacing = { [weak self] _ in self?.framePacingSettings() ?? [:] }
        model.paneShown = { [weak self] in self.map { $0.window != nil && !$0.isHidden } ?? false }
        model.onTabKeyChange = { [weak self] in self?.announceTab() }
        model.onPaintReport = { [weak self] in self?.documentCoverPaintReported() }
        model.onRenderFailed = { [weak self] in self?.pageRenderFailed() }
        model.onRenderRate = { [weak self] full in
            guard let self, self.renderRate == .adaptive else { return }
            self.rendersAtFullRate = full
        }
        model.onDictation = { [weak self] command in self?.dictation.handle(command) }
        // A long recording is an upload of the chat: in its folder on this Mac (it goes with the chat),
        // else at the top; the App's launch sweep removes either after 30 days.
        dictation.chatSession = { [weak model] in model?.sessionId }
        model.onDictationRecording = { [weak self] path, session in self?.dictation.takeRecording(path, session: session) }
        model.onDictationRecordingUnsent = { [weak self] recording, session in self?.dictation.giveBackRecording(recording, session: session) }
        dictation.recordingFolder = { [weak model] in
            model.flatMap { ChatUploadFolders.standard?.freshUpload(session: $0.onLocalPaths?() == true ? $0.sessionId : nil) }
        }
        // A frame that grants needs a real gesture in this pane; page script cannot make one.
        gestureMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            // AppKit calls a local monitor on the main thread; anywhere else, no gesture (fail closed).
            guard Thread.isMainThread else { return event }
            // main-proof: guarded by Thread.isMainThread above (AppKit calls local monitors on main; the decision must read focus and bounds before dispatch, so no hop)
            MainActor.assumeIsolated { self?.monitored(event) }
            return event
        }
        installTransport()
        installContextMenu()
        ground.install(in: self); performWithTheme { ground.paint(AgentPaneTheme.pageBackground(themeTokens, surface: surfaceKind, backgrounds: themeScope.surfaceBackgrounds)) }
        if page == nil {
            navigation.view = self; webView.navigationDelegate = navigation; webView.uiDelegate = fileChooser
            performWithTheme { AgentPaneTheme.refreshLegacyDocumentStartTheme(in: webView, tokens: themeTokens, surface: surfaceKind, backgrounds: themeScope.surfaceBackgrounds) }
            addSubview(webView)
            model.pageStamps.mark("webview_load")
            source.load(into: webView)
        }
        beginLoadingState()
        Self.logger.info("agent pane webview loading source=\(source.logDescription, privacy: .public) bundled=\(Self.bundledPage != nil, privacy: .public)")
        observeMotion()
        observeUIScale()
        observeIconFamily()
        observeLanguage()
        observeAcpmuxAnswers()
        model.onCloudTeamChange = { [weak self] in self?.evaluateScript(AgentPaneCloudMachines.teamChangeScript) }
        installSessionInfo()
        model.onToastAvoidance = { [weak self] in self?.toastAvoidanceMoved() }
        model.onToast = { [weak self] toast in
            guard let window = self?.window else { return }
            CmuxToastCenter.shared.show(toast, in: window)
        }
        installHostGlass()
    }

    private func applyIconFamily() {
        let family = AgentPaneTunables.pageDocument.attributes["icon-family"] ?? ""
        if let page {
            page.setDocumentAttribute("icon-family", family)
        } else {
            // The old host has no PageWebView live-attribute bridge; update its document
            // directly so Debug Settings changes reach already-open chats too.
            evaluateScript("document.documentElement?.setAttribute('data-icon-family', '\(family)');")
        }
    }

    private func observeIconFamily() {
        applyIconFamily()
        iconFamilyObservation = Task { [weak self] in
            for await _ in ObservationStream({ IconFamily.tunable.value }) {
                guard let self else { return }
                self.applyIconFamily()
            }
        }
    }

    private func observeMotion() {
        motionObservation = Task { [weak self] in
            for await _ in ObservationStream({ (Motion.speed, Motion.web.isEnabled, Motion.indicators.isEnabled, DesignSettings.shared.statusIndicator.animation, DesignSettings.shared.focusRing.enabled, DesignSettings.shared.homeCardStyle) }) {
                guard let self else { return }
                self.applyTheme()
            }
        }
        // Reduce Motion is not observable through Observation.
        reduceMotionObserver = MainActorObservation(NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, center: NSWorkspace.shared.notificationCenter) { [weak self] in
            self?.applyTheme()
        }
        reduceMotionOverrideObserver = MainActorObservation(Motion.reduceMotionDidChange) { [weak self] in
            self?.applyTheme()
        }
    }

    private func observeUIScale() {
        guard page == nil else { return }
        applyZoom()
        uiScaleObservation = Task { [weak self] in
            for await _ in ObservationStream({ (DesignSettings.shared.uiScale, Typography.pageScale, Typography.pageDensityScale, Typography.pageDensityTextScale, Typography.pageRowTextScale, DesignSettings.shared.pageMetrics) }) {
                guard let self else { return }
                self.applyZoom()
            }
        }
    }

    func applyZoom() {
        // The page host applies the UI scale and the interface scale itself, in either engine.
        if let page {
            page.additionalZoom = zoom
            return
        }
        let pageZoom = Double(DesignSettings.shared.uiScale) * zoom
        webView.evaluateJavaScript(DesignSettings.shared.interfaceScaleScript(pageZoom: pageZoom), completionHandler: nil)
        webView.pageZoom = pageZoom
        glassFeed.refresh() // the zoom moves the art's rect in CSS px
    }

    // cx-t7hu: not an isolated deinit; its runtime hop traps when released inside an action's task-local scope.
    nonisolated deinit {
        guard Thread.isMainThread else { return } // main-proof: returns off the main thread
        MainActor.assumeIsolated {
            uiScaleObservation?.cancel()
            languageObservation?.cancel()
            acpmuxAnswerObservation?.cancel()
            gitHubChangeObservation?.cancel()
            actAsMePill.stop()
            model.sessionInfo.hostObservation?.cancel()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func layout() {
        super.layout()
        if projectPaletteID != nil { onProjectPaletteLayout?() }
        let frame = topBar.placeBar(pageIn: bounds)
        // A held page has the size its pane rests at, once: a pane on a spring gives it no size it leaves again.
        let shown = holdsPageAway ? heldPageFrame(of: frame) : frame
        if let page {
            let moved = page.frame != shown
            page.frame = shown
            // Held away and back (an adopted chat drew), or resized: the native holes follow the page.
            if moved { applyNativeRects() }
            // Out of sight for a paint hold: its window follows it there and it draws (a hidden Chromium page draws no frame).
            if moved, drawsUnseenForHold { page.chromiumWindowMoved(); page.setChromiumVisibility(true) }
        } else { webView.frame = shown }
        placeChromiumMove(at: frame)
        ground.place(in: frame, of: self)
        if loadingView.superview === self { loadingView.frame = topBar.contentFrame(in: bounds) }
        layOutDocumentCover(frame)
        layoutSessionInfo()
        layoutHostGlass()
        // A pane resized or moved under shown toasts: they stay clear of its composer.
        toastAvoidanceMoved()
        redraw.laidOut(self)
    }

    public let renderRate: AgentPaneRenderRate
    /// The display's refresh rate when the pane has no window screen to ask
    /// (tests set it).
    var displayFramesPerSecond: () -> Int = { NSScreen.main?.maximumFramesPerSecond ?? 60 }

    /// The re-apply of the last rate change, while it runs.
    var rateReapply: Task<Void, Never>?
    /// An image of the page as shown; nil skips the re-apply (tests set it).
    lazy var snapshotPage: () async -> NSImage? = { [weak self] in
        await self?.pageSnapshot()
    }
    /// Times the re-apply's steps (tests set it).
    var clock: any Clock<Duration> = ContinuousClock()

    /// Toggle Dictation (the shortcut, palette or menu). From a key press,
    /// holding the key past a moment makes it push-to-talk: dictation stops
    /// when the key comes up. `byPerson` is false for automation's runs (`cmux action run`), which
    /// never hand off: a hand-off types into whichever app is in front.
    public func toggleDictation(from event: NSEvent? = NSApp.currentEvent, byPerson: Bool = true) {
        // A dictation app the person picked (`agentPane.dictationSource`) gets the press instead,
        // as the mic's click does (`dictation.handoff`). macOS Dictation writes where the keyboard
        // is, so the pane's page takes it first, in whichever engine shows it (the page keeps its
        // prompt focused).
        model.hostTouch.mark("dictation") // its text goes to this page: the host says so before the page does
        if model.composer.dictationSource == .macos { focusChat() }
        // A session of cmux's own that still runs ends first, as the mic's click ends it, whatever
        // the source is now.
        if !dictation.phase.isStartable {
            dictation.toggle(from: event)
            return
        }
        // A hand-off types into another app: only for the person's own key or click (Globe-D, the
        // Edit menu, the palette), never a posted one or a script's run.
        let person = byPerson && (event ?? NSApp.currentEvent).map { AgentPanePersonInput.isPerson($0, sources: eventSources) } == true
        let handOff = person || model.composer.dictationSource == .cmux
        switch handOff ? model.dictationHandoff.handOff(model.composer) : .notPersons {
        case nil: return
        case .ownDictation: dictation.toggle(from: event)
        case let failure?:
            // The composer says why, naming the app, as for the mic's click; the old host has no stream.
            if pageEvents?.publish(.dictationHandoff(failure: AgentPaneDictationHandoff.code(failure))) != true { NSSound.beep() }
        }
    }

    /// Stops whichever agent pane is dictating, keeping its words, so the
    /// shortcut ends a session started in a tab that is no longer in front.
    /// False when none is.
    @discardableResult
    public static func stopDictation() -> Bool {
        DictationMicrophone.shared.stopListening()
    }

    /// This page carries a Cloud chat started from it, in place (``AgentPaneModel/rehome(onto:seed:)``): its
    /// socket closes, and the page's own reconnect (the React tree stays mounted, its transcript, composer and
    /// scroll with it) asks `host`, which starts the chat there from `seed`. One page from Enter to the end.
    public func rehome(onto host: any AgentPaneHostProviding, seed: AgentPaneSeedSource?) {
        model.rehome(onto: host, seed: seed)
        if let connection = model.transport.connection { model.transport.close(connection: connection) }
    }

    /// Stops the page (and its WebSocket) for good; call when the tab closes.
    public func close() {
        // A drive's hover goes with the page.
        for drive in Array(heldDrives.values) { drive.trigger("teardown") }
        model.pageClosed = true // it leaves the live pages (``AgentPageLiveness``)
        // A closed page must not notify the pane that used to host it after it leaves.
        onNativeToolOwnerChange = nil
        // A closed chat leaves its crash group: a sibling's Reload must not reload it.
        terminations.forget(self)
        crashRetry.cancel()
        personReload?.cancel()
        personReload = nil
        dismissProjectPalette()
        popupHostStorage?.hide()
        rateReapply?.cancel()
        motionObservation?.cancel()
        motionObservation = nil
        iconFamilyObservation?.cancel()
        iconFamilyObservation = nil
        languageObservation?.cancel()
        languageObservation = nil
        acpmuxAnswerObservation?.cancel()
        acpmuxAnswerObservation = nil
        model.sessionInfo.hostObservation?.cancel()
        model.sessionInfo.hostObservation = nil
        model.sessionInfo.onChange = nil
        model.sessionInfo.update(nil)
        applySessionInfo()
        reduceMotionObserver = nil
        reduceMotionOverrideObserver = nil
        dictation.close()
        model.readAloud?.stop(owner: model)
        // A Cloud start's question in this pane can no longer be answered: its start goes on without one.
        model.cloudAsks.endAll()
        model.shell.terminateAll()
        if let gestureMonitor { NSEvent.removeMonitor(gestureMonitor) }
        gestureMonitor = nil
        if let connection = model.transport.connection { model.transport.close(connection: connection) }
        model.transport.deliver = nil
        model.transport.onOtherInstall = nil
        model.transport.recoverPersonProof = nil
        model.transport.onRemoteApprovalsOff = nil
        model.transport.onPeerApprovalsOff = nil
        model.onTabRowToolMenuRequested = nil
        model.onCustomizationsMenuRequested = nil
        model.onNewTabToolbarMenuRect = nil
        toolbarMenuPresenter.dismiss()
        toolbarMenuAnchor?.removeFromSuperview()
        toolbarMenuAnchor = nil
        onNativeToolMenuRequested = nil
        model.transport.onQuestionStateChanged = nil
        model.onQuestionKeySessionChange = nil
        questionKeyBinding = nil
        page?.onVisibilityChanged = nil
        hideRemoteApprovalsOff()
        transportPacer?.stop()
        removeContextMenu()
        if let page {
            if let wk = page.webKitViewIfLoaded {
                wk.stopLoading()
                // A Chromium chat's WebKit view never loaded: a blank load would start a process to close.
                if wk.url != nil { wk.loadHTMLString("", baseURL: nil) }
            }
            // The page host retires its web view (WebViewRetirement).
            page.close()
        } else if let ownWebView {
            ownWebView.configuration.userContentController.removeScriptMessageHandler(forName: AgentPaneRequest.handlerName, contentWorld: .page)
            ownWebView.navigationDelegate = nil
            ownWebView.stopLoading()
            ownWebView.loadHTMLString("", baseURL: nil)
            WebViewRetirement.retire(ownWebView)
        }
        removeFromSuperview()
    }

    /// Another tab took the pane: stop listening, keep the words.
    public override func viewDidHide() {
        super.viewDidHide()
        dictation.handle(.stop)
        dismissProjectPalette()
        toolbarMenuPresenter.dismiss()
        popupHostStorage?.dismiss()
        // Hidden, itself or an ancestor (a workspace switch): toasts stop avoiding its composer.
        toastAvoidanceMoved()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    /// Called by a pane when AppKit reparents this page, so native toolbar ownership cannot stay stale.
    public var onNativeToolOwnerChange: (() -> Void)?
    /// Called by the page's palette to open a native tab-row menu.
    public var onNativeToolMenuRequested: ((String, String?) -> Void)?

    public override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        themeFollower.rebind(); if superview != nil { applyTheme() }; redraw.paneWired(self); loadingView.sightMayHaveChanged() // parked or back in a pane
        // Left the drawn keep by any path (a pane took it back, the closed-tab retirer moved it): no longer away.
        if page?.isDrawnAway == true, AgentPageDrawnParking.holding(self) == nil { cameBackDrawn() }
        // Parked off screen or back in a pane, in the same window (no window move tells the probe): the socket
        // hears whether anyone sees it (``AgentPaneFramePacer/parkedAway(_:)``).
        transportPacer?.visibilityChanged()
        onNativeToolOwnerChange?()
    }

    /// Shown again, itself or a hidden ancestor (a workspace switch): toasts avoid its composer again.
    public override func viewDidUnhide() {
        super.viewDidUnhide()
        toastAvoidanceMoved()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Out of a window a drive's hover can't be released; back in one it can.
        for drive in Array(heldDrives.values) { drive.viewMoved(inWindow: window != nil) }
        // Its tab or window closed, or it moved out of sight: stop listening, keep the words.
        if window == nil {
            dictation.handle(.stop)
            dismissProjectPalette()
            popupHostStorage?.dismiss()
            // The rect it last told a window belongs to that window: moved into another one (even
            // at the same frame), it tells the new window afresh.
            lastToastAvoidance = .zero
        } else {
            // The composer's + > Attach files or images opens without making a panel (PageOpenPanel).
            openPanel?.warmWhenIdle()
            // The window's toasts stay clear of its composer.
            toastAvoidanceMoved()
            // A chat (not a new tab's page) shown before the launch's pane region is ready: the restored front tab is a chat.
            // Chats outside the focused pane wait for that region (`AgentTabStore.deferAtLaunch`); `cmux app launch-times`, CMUX-119.
            if model.newTab == nil, !LaunchReveal.shared.isReady(.pane) { AgentPaneLaunchTimings.shared.mark(LaunchPriorChat.frontMark) }
        }
        applyTheme()
    }

    /// Low Power Mode turning on cancels a sidebar hover the page still waits on (`forwardHover`);
    /// made on the first hover, released with the view.
    var hoverPowerWatch: LowPowerModeObservation?

    /// Runs a script in the page (tests record them).
    lazy var evaluateScript: (String) -> Void = { [weak self] script in
        guard let self else { return }
        if let page = self.page { page.evaluate(script) } else { self.webView.evaluateJavaScript(script, completionHandler: nil) }
    }

    /// Focus Location Bar on a new tab page: the omnibar row's field over it (``AgentPaneTopBar``), else the page's field,
    /// text selected; the page takes the window's keys first (a Chromium page without them typed nowhere).
    public func focusLocation() {
        if topBar.focusLocation() { return }
        focusChat()
        deliver([.focusLocation], scripts: ["window.dispatchEvent(new Event('acpmux-focus-location'))"])
    }

    /// The page's surface for overrides (R55): new tab page until a chat starts.
    var surfaceKind: SurfaceKind { model.newTab != nil ? .newTabPage : .agentPane }

    /// Pushes ``shortcuts`` to the page.
    func applyShortcuts() {
        deliver([.shortcuts(shortcuts)], scripts: shortcuts.script().map { [$0] } ?? [])
    }

    /// Pushes this view's scope tokens to the page (and to the area WebKit
    /// shows before the page paints); again when `surfaceKind` changes. The page gets a push
    /// only when its theme differs from the last one it got; `force` pushes it anyway (a page
    /// that just loaded has none). It runs in this view's scope (`performWithTheme`): whether the
    /// window is see-through here comes from that scope's picture and tint, not the app's (a
    /// workspace's picture at background-opacity 1 painted the chat opaque over it).
    public func applyTheme(force: Bool = false) {
        performWithTheme { applyThemeInScope(force: force) }
    }

    private func applyThemeInScope(force: Bool) {
        themeFollower.rebind()
        let tokens = themeTokens
        let surface = surfaceKind
        webKitViewIfLoaded?.underPageBackgroundColor = AgentPaneTheme.underPageColor(tokens, surface: surface).nsColor
        ground.paint(AgentPaneTheme.pageBackground(tokens, surface: surface, backgrounds: themeScope.surfaceBackgrounds))
        themeCrashNotice(tokens)
        themeSessionInfo(tokens)
        themeHostGlass()
        themeLoadingState(tokens)
        page?.themeSurface = surface
        if let pageEvents {
            guard let event = AgentPageEvent.theme(tokens, surface: surface), force || event != deliveredThemeEvent else { return }
            deliveredThemeEvent = event
            if !pageEvents.publish(event), let connection = model.transport.connection {
                model.transport.close(connection: connection)
            }
        } else {
            AgentPaneTheme.refreshLegacyDocumentStartTheme(in: webView, tokens: tokens, surface: surface, backgrounds: themeScope.surfaceBackgrounds)
            if let script = AgentPaneTheme.script(tokens, surface: surface), force || script != deliveredThemeScript {
                deliveredThemeScript = script; evaluateScript(script)
            }
            // After the theme, which sets `data-glass`; a forced push is a new document or its handshake.
            glassFeed.refresh(newDocument: force)
        }
    }

    /// Sends a push to the page: events on the page host, scripts on the old host (only built there).
    func deliver(_ events: [AgentPageEvent], scripts: @autoclosure () -> [String]) {
        if let pageEvents {
            for event in events where !pageEvents.publish(event) {
                if let connection = model.transport.connection { model.transport.close(connection: connection) }
                break
            }
        } else {
            for script in scripts() { evaluateScript(script) }
        }
    }

    /// Publishes a Cloud preview port event: an event on the page host, the store's window hook on
    /// the old host (`agent.pageHost` off, the default; cloudPreviewPorts.ts).
    public func cloudPreviewPortOpened(port: Int, process: String?, machineID: String? = nil,
                                       state: String = "up", known: Bool = false) {
        let event = AgentPageEvent.cloudPreviewPort(port: port, process: process, machineID: machineID, state: state, known: known)
        deliver([event], scripts: [event.cloudPreviewPortScript])
    }
}
