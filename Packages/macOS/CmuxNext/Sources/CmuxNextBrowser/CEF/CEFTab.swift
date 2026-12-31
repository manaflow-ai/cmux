public import AppKit
public import CmuxNextDesign
public import Foundation
public import Observation
public import CmuxNextCompat
public import CmuxNextWakeups

/// A Chromium tab (CEF fork, Chrome style). Its page is a child window that
/// tracks `contentView` (`.childWindow` presentation). The Chromium browser
/// is created the first time the tab is shown, so hidden background tabs
/// cost nothing until selected.
@Observable
public final class CEFTab: BrowserTab, BrowserOcclusionHosting, BrowserExtensionActionHosting, BrowserDevToolsHosting, BrowserHangAnswering,
    BrowserAgentFileChoosing, BrowserCacheBypassingReload {
    public let id: BrowserTabID
    public let engineKind: BrowserEngineKind = .cef
    public let profileID: BrowserProfileID
    /// `.inTree` while in-tree pages are on (decided at launch for the process), else `.childWindow`; a page the fork
    /// refused twice went back to its own window (``CEFInTreeHosting/fellBack``) and is `.childWindow` too.
    public var presentation: BrowserPresentation {
        InTreePages.shared.isActive && host.hostView.inTree.isAllowed && !host.hostView.inTree.fellBack ? .inTree : .childWindow
    }

    public var state: BrowserTabState { machine.state }; public var loadProgress: Double { machine.loadProgress }
    public internal(set) var favicon: NSImage?
    public internal(set) var pendingPrompts: [BrowserPrompt] = []
    public internal(set) var extensionActions: [CEFExtensionAction] = []
    public internal(set) var openExtensionPopup: String?
    @ObservationIgnored public var extensionActionAnchor: ((String) -> CGRect?)?

    @ObservationIgnored public weak var delegate: (any BrowserTabDelegate)?
    @ObservationIgnored public weak var keyRouter: (any BrowserKeyRouting)?
    /// Permission use of the current document (Page Info).
    @ObservationIgnored public let pageInfoActivity = PageInfoActivity()
    /// Chrome's automatic-downloads rule for this page (CEFTab+Prompts).
    @ObservationIgnored public internal(set) lazy var automaticDownloads = makeAutomaticDownloadGate()
    /// A restored tab's own first load (no gesture: the tab was shown after a relaunch) may not start a download
    /// (`CEFDownloads`): its address turned into a download in the run before, and every relaunch downloaded it
    /// again. A person's gesture, load, reload or history step, or a committed document, ends it.
    @ObservationIgnored public var refusesDownloadsUntilGesture = false

    /// Chromium browser identifier once created.
    @ObservationIgnored public private(set) var browserID: Int32?
    /// Set once by `markAgentDriven`; saved passwords do not fill in this tab.
    @ObservationIgnored public internal(set) var isAgentDriven = false
    /// The agent session that last drove this page (``BrowserTab/noteAgentSession(_:)``).
    @ObservationIgnored public private(set) var agentSessionID: String?
    public func noteAgentSession(_ session: String) { agentSessionID = session }
    /// The fork refuses this page's WebAuthn now (CMUX_WEBAUTHN_MODE_REFUSE, set by ``applyWebAuthnRefusal()`` or
    /// copied by the fork from an opener that had it), until the person takes the page (``allowWebAuthnForPerson()``).
    @ObservationIgnored var webAuthnRefused = false
    /// Passkey hand-offs whose trigger runs now (``handOverWebAuthn(during:)``): their click is the person's.
    @ObservationIgnored var webAuthnHandOvers = 0
    /// The fork records this page's visits as an agent's now (``applyHistoryActor()``, or copied from a popup's opener).
    @ObservationIgnored var historyActorMarked = false
    /// An agent acted in the page (``markAgentDriven()``) since the person last took it (their input or a hand-off):
    /// its WebAuthn is refused then. An agent's reads (``markAgentReading()``) leave it as it is.
    @ObservationIgnored var webAuthnAgentActs = false
    /// An extension's popup window shown over a pane (`CEFPaneHost+PopupWindows`): its host holds the window.
    public var isExtensionWindow: Bool { host.popupWindow != nil }
    @ObservationIgnored var passwordFill = PasswordFillState()
    /// The current omnibox edit's texts and matches, sent to the predictor (CEFTab+OmniboxPreload).
    @ObservationIgnored var omniboxRegistrations: [OmniboxPendingLearns.Registration] = []
    /// The browser host's raw DevTools relay of this page.
    @ObservationIgnored public private(set) lazy var agentRelay = CEFAgentRelay(tab: self)
    /// Files an agent offered this page's next file chooser; Chromium sends choosers to the app while one
    /// stands (`CEFRuntime+FileDialogs`).
    @ObservationIgnored public private(set) lazy var agentFiles: BrowserAgentFiles = {
        let files = BrowserAgentFiles()
        files.onArmedChange = { [weak self] armed in
            guard let self else { return }
            runtime.agentFileOfferChanged(self, armed: armed)
        }
        return files
    }()

    /// Rects in `contentView` coordinates where native UI covers the page.
    public var occlusionRects: [CGRect] = [] {
        didSet { applyOcclusion() }
    }

    /// Rounded native UI in `contentView` coordinates (the prompt and find
    /// bars, `BrowserRoundedOcclusionHosting`): holes with their corners, so the page shows around them.
    var roundedOcclusions: [CEFClipShape.RoundedRect] = [] {
        didSet { if roundedOcclusions != oldValue { applyOcclusion() } }
    }

    /// The hovered link's text (``BrowserTab/linkStatus``), from Chromium's
    /// status message; Chrome's own status bubble is off.
    public internal(set) var linkStatus: String?

    /// DevTools of this page (docked in `contentView` or in a window).
    public internal(set) var devTools: BrowserDevToolsState
    /// DevTools placement (layout, docked views, window); writes `devTools`.
    @ObservationIgnored let devToolsController: CEFDevToolsController
    /// cmux's header over Chromium's side panel (`CEFSidePanelController`).
    @ObservationIgnored private(set) lazy var sidePanel = CEFSidePanelController(tab: self)
    /// A toolbar click that came before the browser existed.
    @ObservationIgnored var pendingExtensionAction: (id: String, anchor: CGRect)?
    @ObservationIgnored public weak var devToolsObserver: (any BrowserDevToolsObserving)?
    /// The page's Developer Tools modes (cache off, throttling, overlays,
    /// emulated media) that cmux's DevTools session set (`WebDevToolsToggles`).
    @ObservationIgnored public var devToolsModes = WebDevToolsToggles()
    /// The color scheme the tab was asked for (`BrowserPageModes.colorScheme`).
    /// `.system` resolves to the view's appearance on every send, so a theme
    /// change reaches the page (`CEFTab+ColorScheme`).
    @ObservationIgnored var colorScheme: BrowserColorScheme = .system

    @ObservationIgnored let machine = ObservableBrowserTabState()
    /// The one automatic reload a memory end of the renderer owes (``BrowserExitRecovery``).
    @ObservationIgnored var exitRecovery = BrowserExitRecovery()
    /// Ends the renderer of a page that stays hung while hidden, where no one sees its "Page unresponsive"
    /// card (``BrowserHiddenHangBound``, hq#13463). A test gives it a manual clock.
    @ObservationIgnored lazy var hiddenHangBound = BrowserHiddenHangBound(
        owner: "CEFTab.hiddenHang",
        mayEnd: { [weak self] in self?.mayEndHiddenHungRenderer ?? false },
        end: { [weak self] in self?.endHiddenHungRenderer() })
    /// The renderer's next end is the hidden-hang bound's, not a crash or the person's Exit page.
    @ObservationIgnored var rendererEndedForHang = false
    /// The system's memory pressure, read when the renderer ends; a test gives a fixed level.
    @ObservationIgnored var memoryPressure: () -> MemoryPressureLevel = { KernelMemoryPressureLevel().read() }
    /// Title changes reach `machine` at most 4 a second (`TitleCoalescer`, idle power).
    @ObservationIgnored var titleCoalescer = TitleCoalescer()
    @ObservationIgnored let titleTimer = DemandTimer(owner: "CEFTab.title")
    /// The bounded wait of a document's background read before it settles (`documentDidPaint`). A test gives it a
    /// manual clock.
    @ObservationIgnored var settleTimer = DemandTimer(owner: "CEFTab.settle")
    @ObservationIgnored var isCreationPending = false {
        // The browser is on its way: a load `load` kept for it starts now (``startLoadAwaitingBrowser()``).
        didSet { if isCreationPending { startLoadAwaitingBrowser() } }
    }
    /// `load` gave the page an address while it had no browser and none was on its way: the load starts when one is
    /// (``startLoadAwaitingBrowser()``), not before, since Chromium loads nothing until then.
    @ObservationIgnored var loadAwaitsBrowser = false
    @ObservationIgnored var navigation: BrowserNavigationID?
    @ObservationIgnored var nextNavigation: UInt64 = 0
    @ObservationIgnored var pendingURL: URL?
    /// The page `attach` loads: an agent-driven tab was created blank
    /// (`takeInitialURLString`).
    @ObservationIgnored var loadAfterAttach: URL?
    /// An address loaded after the browser's creation started and before it exists: the creation
    /// already took its URL (`takeInitialURLString`), so `attach` loads this one. The last one wins.
    @ObservationIgnored var loadSinceCreation: URL?
    /// Focus cmux asked for while the page could not take it (no browser yet, or not shown):
    /// granted once the page shows (``grantPendingFocusIfShown()``).
    @ObservationIgnored var pendingFocus = false {
        didSet {
            guard pendingFocus != oldValue else { return }
            // The ask is granted or taken back: nothing waits for its window to come on screen any more.
            if !pendingFocus { runtime.asksAwaitingWindow[ObjectIdentifier(self)] = nil }
            if pendingFocus { pendingFocusSince = .now } else if let since = pendingFocusSince {
                // How long the ask waited (a key typed meanwhile is held, ``BrowserTab/pageReady``): read from the input journal.
                let waited = ContinuousClock.now - since
                host.lifecycleTrace.record(id, "focus-wait ms=\(Int((waited / .milliseconds(1)).rounded())) loaded=\(hasDocument)")
            }
        }
    }
    /// When ``pendingFocus`` last became true.
    @ObservationIgnored private var pendingFocusSince: ContinuousClock.Instant?
    /// The page's view became shown in this main-thread turn (``pageDidAppear()``): it takes no key focus before the turn's frame commits.
    @ObservationIgnored var appearedThisTurn = false
    /// True while cmux's own `SetFocus(true)` runs (`chromiumRequestsFocus`).
    @ObservationIgnored var isGrantingFocus = false
    /// True while fork API 30 is keeping this child-window page active through cmux's key window.
    @ObservationIgnored var isEmbedderActive = false
    /// The app's key window (``CEFKeyWindows``): a grant reads it and may move it.
    @ObservationIgnored var keyWindows = CEFKeyWindows.appKit
    /// The page window a grant of this page left with the keys (``grantFocus(_:)``); nil once the page lost the focus.
    @ObservationIgnored weak var keyedPageWindow: NSWindow?
    /// Navigation state to restore once the browser exists (created with
    /// an empty URL so its history starts empty).
    @ObservationIgnored var pendingRestore: String?
    /// The tab showed a real page (or a page opened it). A page-created tab
    /// stays on the pane ground until its document background is sampled.
    /// Settable inside the module, not only this file: `reachedFirstRealPage`
    /// is in `CEFTab+LoadingBackground` with the rest of the page background.
    @ObservationIgnored var pastFirstRealPage = false
    /// The document's own background, 0xAARRGGBB, once read (nil: Chromium's
    /// white); counts for resize gaps (`CEFTab+ResizeBackdrop`).
    @ObservationIgnored var pageBackdropARGB: UInt32?
    /// The website's top chrome/theme color, 0xAARRGGBB, observable by `BrowserChromeView` so the omnibar matches the page.
    public internal(set) var pageChromeARGB: UInt32?
    /// Per-tab origin and visibility state for live website header sampling (`PageChromeSamplingState`).
    @ObservationIgnored var pageChromeSampling = PageChromeSamplingState()
    /// The last read found no background of the document's own and a dark color scheme: Blink paints its dark canvas
    /// (over a white page base), which the resize gap and a closing pane show.
    @ObservationIgnored var pageCanvasDark = false
    /// The document (`pageBackdropDocument`) whose background read is in flight from its paint or load end
    /// (`documentDidPaint`), so the second of the two events starts no second read.
    @ObservationIgnored var pageBackdropReading: Int?
    /// A load end or stop came while that read was in flight: one more read follows its answer.
    @ObservationIgnored var pageBackdropReReadOwed = false
    /// Bumped on each committed document, so a read of the previous one is dropped.
    @ObservationIgnored var pageBackdropDocument = 0
    /// The committed document's load settled, so the page area is its own.
    /// Until then the page is see-through on the pane's own ground, not the
    /// engine's white (`CEFTab+LoadingBackground`).
    @ObservationIgnored var documentSettled = false
    /// The `prefers-color-scheme` a live renderer was last told, so a tab
    /// switch (every one calls `pageThemeDidChange`) costs no DevTools round
    /// trip when nothing changed. Nil whenever no page can be holding that
    /// value: before the browser attaches, once it goes away, and from a
    /// renderer's death until the restart commits a document
    /// (`CEFTab+ColorScheme`, `rendererTerminated`).
    @ObservationIgnored var sentColorScheme: String?
    /// The theme surface whose color a cmux page keeps behind its transparent document (a
    /// `cmux-page://` page in Chromium, `CmuxNextApp` `ChromiumPageHost`); nil for a web page, which
    /// turns white at its first real page like Chrome.
    @ObservationIgnored public var pageThemeSurface: SurfaceKind? {
        didSet { if pageThemeSurface != oldValue { applyPageBackground() } }
    }
    /// The page is see-through (fork API 17): where its document draws no background, the pane and
    /// the window backdrop show, as under a WebKit page that draws none. A cmux page sets it (the page
    /// host, `PageChromiumPage.setSeeThrough`); a web page stays opaque like Chrome.
    @ObservationIgnored public var pageSeeThrough = false {
        didSet { if pageSeeThrough != oldValue { applyPageBackground() } }
    }
    /// Memoized fork background/see-through state for the attached browser so repeated theme syncs and tab switches skip identical shim calls.
    @ObservationIgnored var seeThroughSent = false; @ObservationIgnored var sentBackgroundBrowser: Int32?; @ObservationIgnored var sentBackgroundARGB: UInt32?
    /// Answers the page's requests for its dynamic paths (a cmux page whose scheme entry has
    /// ``CEFPageSchemes/Entry/dynamicPrefixes``); nil answers every one with a 404.
    @ObservationIgnored public var pageResources: (@MainActor (URL, String?) async -> CEFPageResponse)?
    /// What answers a dynamic path in the turn Chromium asks, with no main-actor task queued
    /// (``readyPageResource``, ``detachedPageResource``); a request neither takes asks ``pageResources``.
    @ObservationIgnored public var pageAnswersAtOnce = PageAnswersAtOnce()
    /// A drag of these files from outside the app entered the page (a cmux page hands such a drop
    /// to its host); nil ignores it.
    @ObservationIgnored public var pageFilesDragged: (@MainActor ([URL]) -> Void)?
    /// The drag of files the pane relays to the page (``pageFilesDragged``) ended: true in a drop
    /// on the page (AppKit's `performDragOperation`, its event in dispatch), false when it left the
    /// page or was cancelled. Page script cannot make either; nil ignores it.
    @ObservationIgnored public var pageDragEnded: (@MainActor (Bool) -> Void)?
    /// A real mouse or key event reached the page at this `systemUptime` (a cmux page's gesture), `press`
    /// if a mouse down or key down the page receives (``CEFLinkClickTracker/onGesture``); nil ignores it.
    @ObservationIgnored public var pageUserInput: (@MainActor (TimeInterval, _ press: Bool) -> Void)?
    /// The person pressed Cmd-V in the page, before Chromium pastes (``CEFRuntime/routeKey(_:browser:)``,
    /// the key event in dispatch); nil ignores it.
    @ObservationIgnored public var pagePasted: (@MainActor () -> Void)?
    /// The person picked these files in the app's panel for the page's file chooser. Set, this
    /// page's choosers come to the app (`cmux_shim_browser_set_file_dialogs`); nil leaves them to
    /// Chromium's own panel and its accept filters, as on every other tab.
    @ObservationIgnored public var pageFilesChosen: (@MainActor ([URL]) -> Void)? {
        didSet {
            if (pageFilesChosen == nil) != (oldValue == nil) { runtime.applyFileDialogRoute(self) }
        }
    }

    /// Stops telling the page host about the page's messages, drags, input and pastes (it stopped
    /// listening).
    public func clearPageEventHooks() {
        agentRelay.set(onMessage: nil, onEnd: nil)
        pageFilesDragged = nil
        pageDragEnded = nil
        pageUserInput = nil
        pagePasted = nil
    }

    /// Clears every page-host hook (the page host closed the page): its events, its dynamic paths,
    /// and its file chooser goes back to Chromium.
    public func clearPageHooks() {
        clearPageEventHooks()
        (pageResources, pageAnswersAtOnce) = (nil, PageAnswersAtOnce())
        pageFilesChosen = nil
    }

    /// The file URLs of a PAGE_DRAG_ENTER event's JSON array of absolute paths.
    nonisolated static func dragPaths(_ json: String) -> [URL] {
        guard let paths = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String] else { return [] }
        return paths.filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0) }
    }
    /// URL of the last main-frame load that committed (Chromium's current
    /// entry). Renderer debug URLs (chrome://crash) never commit.
    @ObservationIgnored var committedURL: URL?
    @ObservationIgnored var firstCommittedURL: URL?
    /// When Chromium hears this tab's zoom (``CEFZoomSync``): only for the document the level is for.
    @ObservationIgnored var zoomSync = CEFZoomSync()
    /// An adopted page's commit check and deferred post-thaw URL (`CEFPaneHost.adoptPlaceholder`).
    @ObservationIgnored var adoptedCommitCheck: DemandTimer?; @ObservationIgnored var placeholderThaw: (waiting: Bool, url: String?) = (false, nil)
    /// The address this tab showed from its adoption (``startsAdoptedLoad(to:)``) until a document commits.
    @ObservationIgnored var adoptedAddress: URL?
    /// The first address the tab was asked to load, before any redirect: the page the app opened it for
    /// (``BrowserExternalApps/noteFlowPage(_:)``), which a redirect may never commit.
    @ObservationIgnored var firstRequestedURL: URL?
    /// Chromium's own Back/Forward state; the tab also offers the entries
    /// saved before a relaunch (`restored`).
    @ObservationIgnored var nativeHistory = (back: false, forward: false)
    @ObservationIgnored lazy var restored = CEFRestoredSession(tab: self)
    /// A title Chromium reported before its own navigation (Back, Forward,
    /// a page-initiated load) committed. Back and Forward report the entry's
    /// title first, and a page restored from the back/forward cache never
    /// sets it again, so commit keeps it. Only navigations Chromium started
    /// capture one (`capturesTitleBeforeCommit`); every new navigation id
    /// and every navigation that ends without committing clears it.
    @ObservationIgnored var titleBeforeCommit: String?
    @ObservationIgnored var capturesTitleBeforeCommit = false
    /// The pending find-in-page request (`CEFFindRequests`).
    @ObservationIgnored var findRequests = CEFFindRequests()
    /// The daemon's resolved emulation (`CEFTab+DeviceEmulation`), its last layout size and scale,
    /// whether an override is on the page, and the calls in flight.
    @ObservationIgnored public internal(set) var deviceEmulation: BrowserEmulation?
    @ObservationIgnored var deviceEmulationViewport: BrowserEmulation.Viewport?
    /// View points per CSS px the emulation applies now (the viewport's scale; 1 for none). Observed:
    /// the app announces it to the browser host, which scales an agent's mouse input by it (cx-mogig).
    public internal(set) var emulationInputScale: Double = 1
    /// The emulation turned touch on (a phone or tablet preset). Observed: the app announces it, and the
    /// browser host sends an agent's pointer input as touch, which Chromium answers (cx-3ny35).
    public internal(set) var emulationTouch = false
    @ObservationIgnored var deviceEmulationApplied = false
    @ObservationIgnored var deviceEmulationTask: Task<Void, Never>?
    @ObservationIgnored var deviceEmulationDirty = false
    /// The next emulation run clears this session's metrics first (after DevTools device mode).
    @ObservationIgnored var deviceEmulationNeedsReset = false
    @ObservationIgnored var faviconTask: Task<Void, Never>?
    /// Chromium reported the committed document's favicon (`CEFTab+DocumentFavicon`).
    @ObservationIgnored var faviconReported = false
    /// The read of a document's icon list when Chromium reported none for it (#42435).
    @ObservationIgnored var documentFaviconRead: Task<Void, Never>?
    @ObservationIgnored private(set) var isClosed = false
    /// The flow this tab was opened for (a sign-in, GitHub's install) handed back to the app and asked for the tab's
    /// close (``closeAfterHandoff()``): nobody's close for the page to decide (`CEFTab+UserClose`).
    @ObservationIgnored var handedOff = false
    /// The browser went with the engine's stop for quit (``browserDidClose(closesTab:)`` false), not by
    /// itself: a cmux page on it is not reopened elsewhere and reports no crash (`PageChromiumEvent.engineStopped`).
    @ObservationIgnored public private(set) var browserEndedForQuit = false
    @ObservationIgnored private var isOccluded = false { didSet { if !isOccluded { runtime.extensionActionReads.tabShown(self) } } }
    /// The pane window this tab belongs to. A popup starts in its opener's
    /// Chromium window but belongs to its own popup host from adoption on;
    /// `awaitsWindowMove` is true until Chromium moved it there.
    @ObservationIgnored var host: CEFPaneHost
    @ObservationIgnored var awaitsWindowMove = false
    /// The host of the page that opened this popup: it shows its own page
    /// again once the popup left its window.
    @ObservationIgnored weak var popupOpenerHost: CEFPaneHost?
    /// The pane host of a background tab an agent drives from a window of its own (`CEFPaneHost+AgentHosts`):
    /// the tab goes back there when its pane shows it.
    @ObservationIgnored weak var homeHost: CEFPaneHost?
    /// The App pane that shows this tab next (`willShow(inPane:)`): its view joins that pane's Chromium window when it appears.
    @ObservationIgnored var shownPane: BrowserPaneID?
    /// The host this tab left for a pane host whose window it waits for (`CEFPaneHost.move`): it goes back there if the fork cannot move it in.
    @ObservationIgnored weak var regroupedFrom: CEFPaneHost?
    /// The fork could not move this tab into an agent window: it stays in its pane's window from then on.
    @ObservationIgnored var agentWindowRefused = false
    @ObservationIgnored unowned let runtime: CEFRuntime
    @ObservationIgnored lazy var container: CEFTabContentView = {
        let view = CEFTabContentView()
        view.tab = self
        return view
    }()

    @ObservationIgnored public internal(set) var machineStore: BrowserMachineStore?
    @ObservationIgnored var navigationGuard: BrowserNavigationGuard = .none
    @ObservationIgnored var pendingRerouteURL: URL?

    init(id: BrowserTabID, profile: BrowserProfileID, host: CEFPaneHost, runtime: CEFRuntime) {
        self.id = id
        self.profileID = profile
        self.host = host
        self.runtime = runtime
        let layout = CEFDevToolsLayout.remembered
        devToolsController = CEFDevToolsController(layout: layout)
        devTools = BrowserDevToolsState(dock: layout.dock)
        devToolsController.tab = self
    }

    public var contentView: NSView { container }

    /// The URL the browser is created with. An empty URL creates it without
    /// navigating, which `cmux_tab_restore_navigation` needs, and which an
    /// agent-driven tab uses too: its page loads in `attach`, once the shim
    /// knows the tab is agent-driven (`CEFAgentURLGuard.defersCreationLoad`),
    /// as its first navigation (no blank entry before it).
    func takeInitialURLString() -> String {
        loadAfterAttach = nil
        loadSinceCreation = nil
        guard pendingRestore == nil else { return "" }
        if CEFAgentURLGuard.defersCreationLoad(pendingURL, agentDriven: isAgentDriven) {
            loadAfterAttach = pendingURL
            return ""
        }
        return CEFAgentURLGuard.creationURL(pendingURL, agentDriven: isAgentDriven)
    }

    // MARK: Lifetime (called by CEFPaneHost / CEFRuntime)

    /// The page can take keys from now on: Chromium created its browser and stopped loading with a real document loaded
    /// (or an error page). Before that a key reached the empty document a restore then replaced, a page whose script
    /// had not run, or a document the next navigation of the same load replaced. Once per browser, and again each time
    /// a focus ask that waited for the page to show is granted (``grantPendingFocusIfShown()``).
    @ObservationIgnored public var onReadyForKeys: (@MainActor () -> Void)?
    /// A real page's document loaded and painted (not a blank target or an error page), each time one does: its own
    /// timeline (navigation start, DOMContentLoaded, first contentful paint) is all in. ``onReadyForKeys`` is not that
    /// moment for a page made with no URL: it fires on the empty document at attach, before the page loads its own.
    @ObservationIgnored public var onRealDocumentLoaded: (@MainActor () -> Void)?
    /// Takes this tab's launch marks (``CEFLaunchMarks``); the App points it at its launch-mark log.
    @ObservationIgnored public var onLaunchMark: (@MainActor (String) -> Void)?
    /// ``onReadyForKeys`` was reported for this browser.
    @ObservationIgnored var hasDocument = false
    /// The current document is a real page that finished loading, or an error page (not an aborted load).
    @ObservationIgnored var documentLoaded = false
    /// The current document presented its first frame, with or without content (Chromium's `firstPaint` or
    /// `firstContentfulPaint`, `CEFFirstPaintBridge`, or the page's own answer). Chromium drops input to a new document
    /// before its first paint (lead on STATUS 8055: 11 keys sent 4 ms after loading stopped were lost).
    /// The first such frame of a page a person sees is the launch mark `browser_pane.first_paint` (``CEFLaunchMarks``).
    @ObservationIgnored var documentPainted = false {
        didSet { if documentPainted, !oldValue { reportLaunchMark(CEFLaunchMarks.firstPaint) } }
    }
    /// Chromium stopped loading (its last `.loadingState`).
    @ObservationIgnored var loadingStopped = false
    /// The current document is Chromium's error page for a failed load.
    @ObservationIgnored var committedIsErrorPage = false
    /// A first paint came after this load started and before its first commit: it is the committing document's (the
    /// page channel can reach the app before `.loadStart`; lead on STATUS 8132, set 1 a3 waited the whole bound).
    @ObservationIgnored var paintBeforeCommit = false
    /// This load committed a document already (a later commit in the same load is a replacement, painted afresh).
    @ObservationIgnored var committedThisLoad = false
    /// Chromium is loading (its last `.loadingState`).
    @ObservationIgnored var chromiumLoading = false
    /// Whether the current document painted content, asked of the page (``BrowserFirstPaintScript/query``): it waits
    /// for the first contentful paint, and its observer is buffered, so a paint before it asked still counts. Nil: the
    /// call failed or timed out. A test answers instead.
    @ObservationIgnored var paintQuery: @MainActor (CEFTab) async -> Bool? = CEFTab.askPagePainted

    /// The pending ``paintQuery`` of the current document; a commit or the browser's end cancels it.
    @ObservationIgnored var paintAsk: Task<Void, Never>?

    /// The current document loaded and no paint report came: ask the page once whether it painted. Readiness then never
    /// waits on one pushed event that can be lost (#33940: 1 in 43 restores never got Chromium's first contentful paint
    /// event, and the keys waited the whole 2 s bound). A blank target or an error page needs no paint.
    func askPaintIfLoaded() {
        guard !hasDocument, documentLoaded, !documentPainted, !blankIsDocument, !committedIsErrorPage, paintAsk == nil else { return }
        paintAsk = Task { [weak self] in
            guard let self else { return }
            let painted = await paintQuery(self)
            guard !Task.isCancelled else { return } // a later document committed, or the browser ended
            paintAsk = nil
            guard painted == true, !hasDocument else { return }
            host.lifecycleTrace.record(id, "paint-query painted")
            documentPainted = true
            documentMayTakeKeys()
        }
    }

    /// The page's answer to ``BrowserFirstPaintScript/query``.
    private static func askPagePainted(_ tab: CEFTab) async -> Bool? {
        guard let value = try? await tab.evaluate(BrowserFirstPaintScript.query, world: .isolated, gesture: .cmux) else { return nil }
        return value == .bool(true) ? true : nil
    }

    /// The main frame's document presented its first frame (`CEFFirstPaintBridge`): `contentful` for Chromium's
    /// `firstContentfulPaint`, else its `firstPaint` (a frame with no content: an empty field). Either takes keys.
    func documentDidFirstPaint(contentful: Bool = true) {
        // Chromium's own load (its `.loadingState(true)`), not the app's: a load the app asked for before Chromium began
        // it is no load yet, and a paint then is the document before it.
        if !committedThisLoad { paintBeforeCommit = chromiumLoading } else { documentPainted = true }
        if !hasDocument { host.lifecycleTrace.record(id, "cef-first-paint\(contentful ? "" : " frame-only") committed=\(committedThisLoad) loading=\(chromiumLoading)") }
        documentMayTakeKeys()
    }
    /// The document the tab was asked to show is blank (a New Tab page): its blank document counts as loaded.
    @ObservationIgnored var blankIsDocument = false

    func attach(browser: Int32) {
        browserID = browser
        zoomSync.browserCreated() // its blank first document never hears a zoom: the first commit does
        runtime.ownChatRenderer.attached(ObjectIdentifier(self), browser: browser)
        // A page asked to show something (an address, a saved navigation, an agent's load) waits for that document; a
        // page with nothing to load takes keys now (lead on STATUS 7916: a reopen by address is no saved navigation).
        let navigates = pendingURL != nil || pendingRestore != nil || loadAfterAttach != nil || loadSinceCreation != nil
        host.lifecycleTrace.record(id, "ready-wait navigates=\(navigates) url=\(pendingURL != nil) restore=\(pendingRestore != nil) agent=\(loadAfterAttach != nil)")
        (hasDocument, documentLoaded, documentPainted, loadingStopped) = (false, false, false, false)
        (paintBeforeCommit, committedThisLoad, chromiumLoading) = (false, false, false)
        paintAsk?.cancel()
        paintAsk = nil
        blankIsDocument = pendingURL.map { !PageBackground.isRealPage($0) } ?? false
        isCreationPending = false
        // The page the person waits for: the next spare is made once it arrived (`CEFArrivingPages`).
        if navigates, host.visibleTab === self, !isAgentDriven { runtime.arriving.began(id) }
        CEFAgentURLGuard.applyShimGuard(self)
        // Before any load: an agent tab's page never reaches a passkey ceremony. A new browser starts allowed.
        webAuthnRefused = false
        applyWebAuthnRefusal()
        historyActorMarked = false
        applyHistoryActor()
        // Apply background color & see-through flag before any navigation starts.
        applyPageBackground()
        let committed = loadSinceCreation
        loadSinceCreation = nil
        if committed != nil { (loadAfterAttach, pendingRestore) = (nil, nil) }
        if let url = loadAfterAttach {
            loadAfterAttach = nil
            runtime.shim?.loadURL(browser, url.absoluteString)
        }
        if let committed { runtime.shim?.loadURL(browser, committed.absoluteString) }
        // A page following the app needs the theme's appearance before it
        // paints: Chromium's own window never inherits the view's. This
        // browser has heard nothing yet, whatever an earlier one was told.
        sentColorScheme = nil
        reapplyColorScheme()
        applyPasswordFill()
        leaveAutomaticDownloadsToCmux(browser)
        if pageFilesChosen != nil { runtime.applyFileDialogRoute(self) }
        applyDeviceEmulation()
        agentRelay.browserAttached()
        if host.freezesPlaceholder, host.placeholder === self { freezeNeverShownPage(browser) }
        if machine.state.isAudioMuted { applyAudioMute() }
        // Focus asked for while the page was being created applies only if
        // the page is still shown: CEF's SetFocus activates (orders front)
        // the page window, which for a page that is no longer selected put
        // it back on screen over the pane's current tab.
        let shown = isShown
        host.lifecycleTrace.record(id, "attach pendingFocus=\(pendingFocus) shown=\(shown)")
        // A page shown in this turn keeps the ask: `pageDidAppear` grants it after the turn's frame commit.
        if pendingFocus, shown, !appearedThisTurn {
            pendingFocus = false
            grantFocus(browser)
        }
        if let action = pendingExtensionAction {
            pendingExtensionAction = nil
            runExtensionAction(action.id, anchor: action.anchor)
        }
        if let state = pendingRestore {
            pendingRestore = nil
            // 1 = restored; fork API 10 reports why not (-1 committed entries,
            // -2 navigation not dropped, -3 state does not decode).
            let code = state.withCString { runtime.shim?.tabRestoreNavigation(browser, $0) } ?? 0
            host.lifecycleTrace.record(id, "restore-navigation \(code == 1 ? "ok" : "failed(\(code))")")
            if code != 1, let url = pendingURL { runtime.shim?.loadURL(browser, url.absoluteString) }
        }
        runtime.extensionActionReads.refresh(self)
        if !navigates { documentArrived() }
    }

    /// The page asked to show something may take keys: its main frame's document loaded (or is an error page) and
    /// painted content, in either order.
    func documentMayTakeKeys() {
        // The main frame's document loaded and painted (Chrome's own readiness: subframes such as ads may load for
        // seconds after the page shows and takes clicks, review 6594624994). A blank target or an error page paints
        // nothing of its own.
        guard documentLoaded, documentPainted || blankIsDocument || committedIsErrorPage else { return }
        if documentPainted, !committedIsErrorPage, PageBackground.isRealPage(committedURL) { onRealDocumentLoaded?() }
        documentArrived()
    }

    /// The page takes keys now: Chromium created it, and (a page asked to show something) its document can take them.
    func documentArrived() {
        guard !hasDocument else { return }
        hasDocument = true
        runtime.arriving.ended(id)
        host.lifecycleTrace.record(id, "ready-for-keys")
        reportLaunchMark(CEFLaunchMarks.inputReady)
        // In tree, an ask whose grant left the keyboard on no view of this page is kept (`grantFocus`): the document
        // drew, so its view is in the container now. A grant that lands reports the page ready itself.
        if pendingFocus, presentation == .inTree {
            grantPendingFocusIfShown()
            if !pendingFocus { return }
        }
        onReadyForKeys?()
    }

    // What the page area shows, and when the document takes it over, are in
    // `CEFTab+LoadingBackground`.

    /// The browser of a page `load` gave an address before it had one is on its way (a pane shows the tab, or its
    /// creation began): the load starts now, so the throbber and Stop show in the frame that shows the page.
    /// Chromium's own load events carry it from there (`CEFTab+Events`).
    func startLoadAwaitingBrowser() {
        guard loadAwaitsBrowser else { return }
        loadAwaitsBrowser = false
        guard !isClosed, browserID == nil, let url = pendingURL, !state.isLoading else { return }
        let id = makeNavigationID()
        navigation = id
        machine.apply(.started(id, url: url))
    }

    /// A background tab Chromium made for a page's link or window.open (`CEFPaneHost.adoptChromiumTab`) shows where
    /// it goes and loads from its adoption, before Chromium's first load event names it: Chromium is on its way
    /// there. Only a web address (an about:, data: or javascript: target may report no load). Chromium's own load
    /// events carry it from there; a tab that already reported a load keeps it. Until a document commits, the address
    /// follows Chromium's visible entry (``withdrawsAdoptedAddress(loading:visible:)``).
    func startsAdoptedLoad(to url: URL) {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), !isClosed, state.url == nil, !state.isLoading else { return }
        let id = makeNavigationID()
        navigation = id
        adoptedAddress = url
        machine.apply(.started(id, url: url))
    }

    /// Chromium's rule for a page-opened tab's address before its first commit (`GetVisibleEntry`): it shows the
    /// pending address only while the opener has not touched the new window's empty document. A load state that no
    /// longer shows it, or a load that ends with no document, takes the adopted address back, so an opener that
    /// writes into the window and stops its load never shows its content under the address it asked for.
    func withdrawsAdoptedAddress(loading: Bool, visible: String) {
        guard adoptedAddress != nil, !loading || visible.isEmpty else { return }
        adoptedAddress = nil
        machine.apply(.pendingAddressWithdrawn)
    }

    /// The placeholder hands its browser to the page that takes it (`CEFPaneHost.adoptPlaceholder`): this tab
    /// forgets it, so its close never closes that browser.
    func handBrowserOver() {
        (browserID, sentBackgroundBrowser, sentBackgroundARGB, seeThroughSent) = (nil, nil, nil, false)
    }

    func creationFailed() {
        isCreationPending = false
        loadAwaitsBrowser = false
        agentRelay.resumeWaiters(false)
        let error = BrowserLoadError(domain: "CEF", code: -1, message: Strings.cefUnavailable, failingURL: pendingURL)
        let id = makeNavigationID()
        machine.apply(.started(id, url: pendingURL))
        machine.apply(.failed(id, error))
    }

    /// Chromium destroyed the browser. `closesTab` is false when quit
    /// closed it (`CEFRuntime.shutdown`): the engine ends, the tab stays in
    /// the daemon and reopens at relaunch.
    func browserDidClose(closesTab: Bool = true) {
        (browserID, sentBackgroundBrowser, sentBackgroundARGB, seeThroughSent) = (nil, nil, nil, false)
        hideExtensionPopups() // its action popup went with the browser: the press monitor ends with it
        runtime.arriving.ended(id); runtime.ownChatRenderer.closed(ObjectIdentifier(self))
        paintAsk?.cancel()
        paintAsk = nil
        // Set before the relay ends: a cmux page reads it in its end (`CEFPageChromiumPage`).
        if !closesTab { browserEndedForQuit = true }
        agentRelay.browserEnded()
        findRequests.cancel()
        dismissPrompts()
        host.removed(self)
        if !isClosed {
            isClosed = true
            if closesTab { emit(.close) }
        }
    }

    func contentDidAppear(in view: CEFTabContentView) {
        guard !isClosed else { return }
        pageDidAppear()
        // The App parked this background tab in the agent render window: it draws from a window of its own.
        let parked = view.window?.identifier == .agentRenderWindow
        if parked, host.lendsToAgent(self) {
            host.lendToAgent(self)
        } else if !parked, homeHost != nil {
            // Stays when the fork cannot move it home or its pane's window is gone: shown from its own window.
            host.returnHome(self)
        }
        // A pane's web tabs share its Chromium window: the ones it does not show are Chromium background tabs.
        if !parked, let shownPane { host.regroup(self, into: shownPane) }
        // A tab that could not move out went home: presenting it there would take the pane's page window.
        if parked, host.visibleTab != nil, host.visibleTab !== self, !host.holdsOwnTab { return }
        host.present(self, in: view)
        view.layoutContent()
        // A tab whose renderer ended while hidden shows the crash notice with its Reload button
        // when shown; only a renderer the system ended for memory reloads, once (`exitRecovery`).
        reloadOwedAfterExit()
        hiddenHangChanged()
    }

    /// Takes the one automatic reload a memory end owes, if the sad tab still shows.
    func reloadOwedAfterExit() {
        guard state.processExit != nil, exitRecovery.takeReload(now: .now) else { return }
        runtime.logger.error("renderer ended tab=\(self.id.rawValue, privacy: .public): reloading once after a memory end")
        reload()
    }

    /// The renderer ended (crash, kill, out of memory, launch failure). The
    /// pane shows the sad tab, now or when the tab is next shown; its Reload
    /// button (or the person's own reload) loads the page again, except that
    /// a renderer the system ended for memory reloads once by itself
    /// (``BrowserExitRecovery``).
    func rendererTerminated(_ exit: BrowserProcessExit) {
        guard !isClosed else { return }
        // A new renderer need not keep the old one's media emulation, so forget
        // what the dead one was told: whichever way the page comes back (Reload
        // from the sad tab), the restarted renderer's
        // `.loadStart` sends the color scheme again rather than trusting a memo
        // no live page ever heard.
        (sentColorScheme, sentBackgroundBrowser, sentBackgroundARGB) = (nil, nil, nil)
        machine.apply(.processExited(exit))
        // After the sad tab, not before it: no first paint or load end is
        // coming for the document that was loading, so the page area stops
        // standing in for it (`CEFTab+LoadingBackground`) -- but settling
        // repaints the base white, and doing that before the view that reads
        // `state.processExit` is laid out shows a white page area for a frame
        // in a dark theme.
        documentDidSettle()
        findRequests.cancel()
        let pressure = memoryPressure()
        hiddenHangBound.cancel()
        let owed: Bool
        if rendererEndedForHang {
            // cmux ended it for staying hung while hidden: the page reloads once when shown.
            rendererEndedForHang = false
            owed = exitRecovery.endedForHang(now: .now)
        } else {
            owed = exitRecovery.processEnded(exit, pressure: pressure, now: .now)
        }
        runtime.recordRendererExit(exit, tab: self, pressure: pressure, reloads: owed)
        if owed, host.visibleTab === self, !isOccluded { reloadOwedAfterExit() }
    }

    /// The App shows this tab in its pane `pane` next (before it binds the tab's page there): the tab joins that
    /// pane's Chromium window when its view appears (`CEFPaneHost.regroup`), so the pane's other tabs are background tabs.
    public func willShow(inPane pane: BrowserPaneID) { shownPane = pane }

    func contentDidDisappear() {
        host.conceal(self)
        hiddenHangChanged()
    }

    func emit(_ intent: BrowserTabIntent) {
        delegate?.browserTab(self, didRequest: intent)
    }

    func inheritDelegates(from opener: CEFTab?) {
        delegate = opener?.delegate
        keyRouter = opener?.keyRouter
        devToolsObserver = opener?.devToolsObserver
    }

    func makeNavigationID() -> BrowserNavigationID {
        clearTitleBeforeCommit()
        nextNavigation += 1
        return BrowserNavigationID(rawValue: nextNavigation)
    }

    // MARK: BrowserTab

    public func load(_ url: URL) {
        guard !isClosed else { return }
        if firstRequestedURL == nil { firstRequestedURL = url }; runtime.ownChatRenderer.navigated(ObjectIdentifier(self), url: url, browser: browserID)
        automaticDownloads.userGesture()
        refusesDownloadsUntilGesture = false
        guard browserID != nil || isCreationPending else {
            // No browser, and none on its way: a page made before any pane shows its tab (a rest on the tab, a
            // hibernated page restored in the background, an agent's read). Chromium makes its browser when a pane
            // shows it or an agent needs one, and loads nothing before, so a navigation started here never ended:
            // the tab read as loading and its strip spun forever (Lawrence 2026-11-23). It keeps the address, as
            // Chrome's unloaded tab does, and loads when its browser is on its way.
            pendingURL = url
            loadAwaitsBrowser = true
            machine.apply(.addressPending(url))
            // If this tab is already the pane's visible tab and not waiting on deferred creation (e.g. an
            // earlier creation failed or was skipped), create its browser now so Reload or typing a URL
            // recovers instead of leaving the tab permanently unloaded. Joining the live window shows it
            // (`CEFPaneHost.ensureCreated`).
            if host.visibleTab === self, !awaitsWindowMove,
               !host.deferredCreations.contains(where: { $0.tab === self }) {
                host.ensureCreated(self)
            }
            return
        }
        loadAwaitsBrowser = false
        let id = makeNavigationID()
        navigation = id
        machine.apply(.started(id, url: url))
        if let browserID {
            if placeholderThaw.waiting { placeholderThaw.url = url.absoluteString } else { CEFTabNavigationOrder.load(self, browser: browserID, url: url.absoluteString, navigation: id) }
        } else {
            pendingURL = url
            // Creation already read the URL: `attach` loads this one.
            if isCreationPending { loadSinceCreation = url }
        }
    }

    public func goBack() {
        refusesDownloadsUntilGesture = false
        if !nativeHistory.back, restored.step(by: -1) { return }
        browserID.map { runtime.shim?.goBack($0) }
    }

    /// Saved forward entries sit right after Chromium's first entry
    /// (`BrowserRestoredHistory`), so they come first from there.
    public func goForward() {
        refusesDownloadsUntilGesture = false
        if !nativeHistory.back, restored.step(by: 1) { return }
        browserID.map { runtime.shim?.goForward($0) }
    }

    public func reload() { reload(bypassingCache: false) }

    public var loadedAgentChatDocument: Int? {
        guard !isClosed, !state.isLoading, state.processExit == nil, documentLoaded, !committedIsErrorPage,
              CEFOwnChatRenderer.isAgentChat(committedURL), pageBackdropDocument > 0 else { return nil }
        return pageBackdropDocument
    }

    @ObservationIgnored private var isolatedReloadDocument: Int?

    public func startIsolatedReload(ofAgentChatDocument document: Int) -> Bool {
        guard loadedAgentChatDocument == document, isolatedReloadDocument != document,
              reloadWithIsolatedAgentChatRenderer() else { return false }
        isolatedReloadDocument = document
        return true
    }

    /// Starts a same-entry reload with a dedicated renderer reservation. The caller must observe the new
    /// document and confirm its renderer is exclusive before using it for measurement.
    public func reloadWithIsolatedAgentChatRenderer() -> Bool {
        guard let browserID, state.processExit == nil, !state.isLoading,
              CEFOwnChatRenderer.isAgentChat(committedURL) else { return false }
        return runtime.shim?.reloadIsolatedAgentChat?(browserID) == 1
    }

    /// Hard Reload (``BrowserCacheBypassingReload``): Chrome's Cmd-Shift-R, the entry ignoring the cache.
    public func reloadBypassingCache() { reload(bypassingCache: true) }

    private func reload(bypassingCache: Bool) {
        refusesDownloadsUntilGesture = false
        guard let browserID else {
            if let url = pendingURL ?? state.url { load(url) }
            return
        }
        switch reloadPlan {
        case .reloadEntry:
            CEFTabNavigationOrder.reload(self, browser: browserID, bypassingCache: bypassingCache)
        case .load(let url):
            // The sad tab clears now, not when the new renderer's first
            // callback arrives.
            let id = makeNavigationID()
            navigation = id
            machine.apply(.started(id, url: url))
            CEFTabNavigationOrder.load(self, browser: browserID, url: url.absoluteString, navigation: id)
        }
    }

    /// How Reload recovers the page.
    enum ReloadPlan: Equatable {
        /// Chromium reloads its current (last committed) entry.
        case reloadEntry
        /// Load this URL (the page died before any load committed).
        case load(URL)
    }

    var reloadPlan: ReloadPlan {
        // With a committed entry Chromium reloads it (history kept); only a
        // page that died before its first commit is loaded by URL.
        guard state.processExit != nil, committedURL == nil, let url = state.url else { return .reloadEntry }
        return .load(url)
    }

    /// Answers "Page unresponsive": wait restarts Chromium's hang timer,
    /// terminate ends the renderer (the sad tab follows).
    public func answerUnresponsivePage(terminate: Bool) {
        guard state.isUnresponsive else { return }
        if let browserID { _ = runtime.shim?.unresponsiveReply(browserID, terminate ? 1 : 0) }
        if !terminate { machine.apply(.unresponsiveChanged(false)); hiddenHangChanged() }
    }

    public func stop() {
        clearTitleBeforeCommit(); placeholderThaw.url = nil
        browserID.map { runtime.shim?.stop($0) }
        machine.apply(.stopped)
    }

    public func setFocused(_ focused: Bool) {
        dropPageWindowWait() // a grant waiting for its page window is asked anew, or taken back
        let shown = isShown
        let wasEmbedderActive = isEmbedderActive
        host.lifecycleTrace.record(id, "focus(\(focused)) created=\(browserID != nil) shown=\(shown)")
        if focused { runtime.ownChatRenderer.focused(ObjectIdentifier(self), url: state.url ?? pendingURL ?? loadAfterAttach, browser: browserID) }
        // Never activate a hidden page's window (see `attach`): a hidden page keeps the ask until it shows.
        let canTake = shown && pageWindowHostHasArea && !appearedThisTurn
        pendingFocus = focused && (!canTake || browserID == nil)
        if !focused {
            keyedPageWindow = nil
            isEmbedderActive = false
        }
        guard !focused || canTake, let browserID else { return }
        if focused { grantFocus(browserID) } else {
            if wasEmbedderActive {
                _ = runtime.shim?.browserSetEmbedderActive?(browserID, 0)
            }
            runtime.shim?.setFocus(browserID, 0)
            if presentation == .inTree { host.hostView.inTree.resignKeyboard(browser: browserID) }
        }
    }

    /// Whether the page is on screen and may take focus: the pane shows it, the content lifecycle
    /// did not hide it, and its view is in a window under no hidden ancestor. The last part covers a
    /// workspace switch hiding an ancestor: Chromium orders the page window out inside AppKit's hide
    /// walk, before this page's own `viewDidHide` conceals it, and a grant there showed the window
    /// again; the cmux window took the keys back, the focus applier asked again, and the main
    /// thread never left that turn (NIGHTLY 1.0.0-nightly.4093446036501). The ancestors' own
    /// `isHidden` is read, not `isHiddenOrHasHiddenAncestor`: AppKit updates that flag view by view
    /// during the same walk, so a view the walk has not reached yet still reads as not hidden.
    /// A page parked in an agent render window (off every screen, a background tab an agent drives)
    /// is not shown: a grant there made its page window key and took the keys from the terminal the
    /// person typed in (NIGHTLY, 2026-11-16). Its ask waits until a pane shows it.
    var isShown: Bool {
        guard host.visibleTab === self, !isOccluded, let window = container.window,
              window.identifier != .agentRenderWindow else { return false }
        return !sequence(first: container as NSView, next: \.superview).contains { $0.isHidden || ($0 as? any ParkingContainer)?.isParkedOffScreen == true }
    }

    /// Grants focus asked for while this page could not take it, once it shows: its view entered a
    /// window (`CEFPaneHost.present`) or the content lifecycle showed it (`setContentVisible`). A
    /// Cmd-N New Tab page (a spare with a browser) asked a moment before it showed and kept no
    /// focus: only a browser's creation used to replay the ask.
    func grantPendingFocusIfShown() {
        guard pendingFocus, isShown, pageWindowHostHasArea, !appearedThisTurn, !awaitsWindowMove, let browserID else { return }
        // Not while the person types in another window (Cmd-N, then Cmd-` before the page painted), or in a panel of
        // this one (a popover, the tab-group editor, the palette): the ask waits until this page's window, or a page
        // window of it, has the keys again (`CEFRuntime.windowBecameKey`). AppKit chrome (the full-screen titlebar
        // window) counts as another window on purpose: the ask waits for the next key change of the window or a page.
        if let key = keyWindows.keyWindow(), let owner = container.window, key !== owner,
           key.parent !== owner || !WindowOverlayHost.isPageWindow(key) {
            host.lifecycleTrace.record(id, "grant kept: another window is key")
            runtime.asksAwaitingWindow[ObjectIdentifier(self)] = CEFAskAwaitingWindow(tab: self, window: owner)
            return
        }
        pendingFocus = false
        host.lifecycleTrace.record(id, "focus(pending) granted")
        grantFocus(browserID)
        // The page has the keys now: a key hold that waited for the grant ends (``BrowserTab/pageReady``).
        if !pendingFocus, hasDocument { onReadyForKeys?() }
    }

    /// Shows the page window (and a docked DevTools) at once, or hides it by
    /// the end of this run-loop turn, before the frame commits. Nothing here
    /// awaits: the hide reads the host's state when it runs, so a later show
    /// can never be undone by it (an older hide that awaited a screenshot
    /// could land on a page shown again meanwhile).
    public func setContentVisible(_ visible: Bool) {
        host.lifecycleTrace.record(id, "visible(\(visible)) was=\(!isOccluded) shown=\(host.visibleTab === self)")
        // A page view syncs its visibility when it is parked or taken back (`PageWebView.setChromiumVisibility`): its
        // page window leaves the window while the view lies outside it (`CEFLayerHosting.isParkedAway`).
        if host.visibleTab === self { host.hostView.layerHosting.placementChanged() }
        if visible, !isOccluded, pastFirstRealPage, documentSettled, !pageChromeSampling.sampledWhileVisible, !pageChromeSampling.samplingInFlight {
            samplePageBackdrop()
        }
        guard visible == isOccluded else { if visible { ensurePresentedIfContainerVisible() }; return }
        isOccluded = !visible
        // Shown again after a hide: the page window may come back without the see-through switch (`SeeThroughReassert`).
        if visible { reassertSeeThrough(.shown) }
        // A hidden cmux page gets cheaper 10 s later: Chromium's memory purge, nothing reloaded (CEFHiddenPageTrim),
        // and its renderer's garbage is collected once hides and closes stop (CEFPageRendererGC).
        if !visible, CEFPageRendererGC.isCmuxPage(state.url) {
            runtime.hiddenPageTrim.pageHidden()
            runtime.pageRendererGC.pageHidden()
        }
        // A hidden page has no pointer over it (Chrome hides the bubble of a background tab).
        if !visible, linkStatus != nil { linkStatus = nil }
        // Show at once; a hide waits for the end of the turn (CEFPaneHost.setNeedsHostVisibility). A page whose view
        // appeared earlier in this turn (a tab switch binds it, then reveals it) takes its first-frame hold here.
        if host.visibleTab === self {
            if visible { let wasHidden = host.hostView.isHidden; host.hostView.isHidden = false; host.holdFirstFrameIfAppeared(self); if wasHidden, !awaitsWindowMove { host.showBrowser(of: self, activate: false); if committedURL == nil, !placeholderThaw.waiting, let browserID, runtime.devToolsFreezes[browserID, default: 0] == 0 { runtime.readPageVisibility(browserID, freezesAtThaw: 0) } } } else { host.setNeedsHostVisibility() }
        } else if visible { ensurePresentedIfContainerVisible() }
        // A DevTools that cmux closed stays hidden until Chromium reports it closed (`closeInThisTurn`).
        devToolsController.views?.host.isHidden = !visible || devToolsController.closing
        if visible { grantPendingFocusIfShown() }
        if visible, host.visibleTab === self { reloadOwedAfterExit() }
        if visible, pastFirstRealPage, documentSettled, !pageChromeSampling.sampledWhileVisible, !pageChromeSampling.samplingInFlight { samplePageBackdrop() }
        hiddenHangChanged()
    }

    /// Whether the content lifecycle hid this page (read by the pane host
    /// when the tab's content view enters a window).
    var isContentHidden: Bool { isOccluded }

    public func setZoom(_ zoom: Double) {
        machine.apply(.zoomChanged(zoom))
        guard let browserID, let level = zoomSync.zoomChanged(state.zoom, navigating: state.phase == .provisional, site: CEFZoomSync.siteKey(state.url)) else { return }
        runtime.shim?.setZoomLevel(browserID, level)
    }

    public func exitContentFullscreen() {
        guard state.isContentFullscreen else { return }
        Task { [runtime] in _ = try? await evaluate("document.exitFullscreen && document.exitFullscreen()", world: .page, gesture: .cmux); withExtendedLifetime(runtime) {} }
    }

    public func showDevTools() { performDevTools(.show) }

    public func close() {
        guard !isClosed else { return }
        isClosed = true
        runtime.arriving.ended(id); runtime.ownChatRenderer.closed(ObjectIdentifier(self))
        agentRelay.resumeWaiters(false)
        agentFiles.withdraw()
        titleTimer.cancel()
        settleTimer.cancel()
        hiddenHangBound.cancel()
        devToolsController.openTimer.cancel()
        faviconTask?.cancel()
        documentFaviconRead?.cancel()
        dismissPrompts()
        if let browserID {
            runtime.shim?.close(browserID)
        } else {
            host.removed(self)
        }
        container.removeFromSuperview()
    }
}
