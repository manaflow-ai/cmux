public import AppKit
import CmuxNextCompat
import CmuxNextDesign
public import CmuxScreenKit
public import CmuxNextDevices
import CmuxNextRemoteView
import CmuxNextWakeups
public import Observation

/// What the pane's chrome shows, beyond `MacScreenSession`'s own state.
@Observable
public final class MacScreenPaneModel {
    public enum Gate: Equatable {
        /// A device's screen (its own cards say where it stands).
        case open
        /// An old pairing-link record: link pairing is no longer supported.
        case unsupported
    }

    public let session: MacScreenSession?
    public internal(set) var name: String
    /// The run a screen link named (`name=`), shown beside the device's name.
    public internal(set) var runName: String?
    /// The device's platform, when the hub lists it: a Linux desktop's cards say how to reach a Linux machine.
    public internal(set) var platform: DevicePlatform?
    public var gate: Gate
    /// The streamed Mac's displays (pixel sizes) and the one shown.
    public internal(set) var displays: [CGSize] = []
    public internal(set) var currentDisplay = 0
    /// The streamed Mac's windows a viewer may show alone (the app pane), and the one shown (nil: a display).
    public internal(set) var windows: [MacScreenAppWindow] = []
    public internal(set) var currentWindow: UInt32?
    /// A picture arrived in this connection.
    public internal(set) var hasFrame = false
    /// This tab has shown the Mac at least once (its connecting card then says Reconnecting).
    public internal(set) var everConnected = false
    /// The screen has the keyboard (control mode).
    public internal(set) var capturesKeyboard = false
    /// DEV builds: the stream uses the TURN relay only (checks the relay path).
    public internal(set) var relayOnly = false
    /// Send System Shortcuts to the Remote Mac (the toolbar's Send Keys menu).
    public internal(set) var systemShortcuts: MacScreenSystemShortcuts?
    /// Set up cmux and Start cmux (the offline card's Start cmux on NAME).
    public internal(set) var deviceSetup: MacScreenDeviceSetup?
    /// The device hub tab's session: its request, approval and ticket; nil for an unsupported record.
    public let hub: MacScreenHubViewer?
    /// While the pane retries a failure on its own: what shows in place of it (``card``); nil otherwise.
    var retryCover: MacScreenRetryCover?
    /// The agent that started this tab's view without a person's click; nil for a person's.
    public internal(set) var startedBy: MacScreenStarter?
    /// Holds the card's in-between states back (``MacScreenCardQuiet``); tests give it a manual clock.
    @ObservationIgnored var quiet = MacScreenCardQuiet()
    /// A look fixed for this pane (the gallery and tests draw one look); nil follows Debug Settings `macScreen.viewerLook`.
    var viewerLookOverride: MacScreenViewerLook?
    /// How the viewer is drawn: the fixed look, else the setting, read live. Reading it tracks the setting (an Observation
    /// dependency on its key), so the pane, toolbar, card and strip of an open viewer follow a change at once.
    var viewerLook: MacScreenViewerLook {
        get { viewerLookOverride ?? MacScreenTunables.viewerLook.value }
        set { viewerLookOverride = newValue }
    }
    /// A readout fixed for this pane (the gallery draws each); nil follows Debug Settings `macScreen.qualityReadout`.
    var qualityReadoutOverride: MacScreenQualityReadout?
    /// Where the stream's rate and quality show, read live like ``viewerLook``.
    var qualityReadout: MacScreenQualityReadout { qualityReadoutOverride ?? MacScreenTunables.qualityReadout.value }
    /// The gallery's bar variant; nil reads Debug Settings.
    var toolbarBarOverride: MacScreenToolbarBar?
    /// How the floating bar arranges its controls, read live like ``viewerLook``.
    var toolbarBar: MacScreenToolbarBar { toolbarBarOverride ?? MacScreenTunables.toolbarBar.value }
    /// The gallery's reveal variant; nil reads Debug Settings.
    var topBarRevealOverride: MacScreenTopBarReveal?
    /// How look A's bar comes back once it fades, read live like ``viewerLook``.
    var topBarReveal: MacScreenTopBarReveal { topBarRevealOverride ?? MacScreenTunables.topBarReveal.value }
    /// The person chose More › Keep Toolbar Shown: the bar stays while live (this tab only).
    var keepsToolbarShown = false
    /// The toolbar's Record button: this stream copied into an MP4 as it arrives.
    public let recording = MacScreenRecording()

    init(session: MacScreenSession?, name: String, platform: DevicePlatform? = nil, gate: Gate, hub: MacScreenHubViewer? = nil) {
        self.session = session
        self.name = name
        self.platform = platform
        self.gate = gate
        self.hub = hub
    }

    /// A View Only device hub session: the picture streams, no input is sent.
    public var viewOnly: Bool { hub?.phase.streamingScope == .view }

    /// Open Terminal and Run Command on this machine show only in a Full Control device hub session: the
    /// person already holds the machine's keyboard there (View Only never gets them). The machine itself
    /// still decides (`MacScreenTabEvents/openTerminal`): this only keeps the items out of a session that
    /// could not use them.
    public var offersTerminal: Bool { hub?.phase.streamingScope == .full }
}

/// What the pane asks of its owner.
public struct MacScreenPaneHandlers {
    /// Close Tab pressed on an ended session.
    public var closeTab: () -> Void = {}
    /// Open the Mac Screen home page in this tab.
    public var openHome: () -> Void = {}
    /// Sign In pressed on a card that says this Mac is not signed in to cmux.
    public var signIn: () -> Void = {}
    /// What that Sign In signs in to ("Signs in to cmux.com"), the line under the card's buttons.
    public var signInBackend: String?
    /// cmux shortcut matcher: true keeps the chord in this app.
    public var isLocalShortcut: (NSEvent) -> Bool = { _ in false }
    /// Whether this screen holds the keyboard may have changed (focus, the
    /// release chord, the session's phase): the system shortcut tap follows.
    public var keyboardChanged: () -> Void = {}
    /// More › Open Terminal on NAME (nil command) or Run Command on NAME… (the line typed): the owner
    /// opens a terminal on the machine this tab shows (``MacScreenTabEvents/openTerminal``).
    public var openTerminal: (_ command: String?) -> Void = { _ in }

    public init() {}
}

/// One Mac Screen tab's screen: a `MacScreenSession` (cmux.rd/1) to one of the user's devices, its
/// video decoded and presented by the remote view pipeline, fitted to the pane, the remote view input surface (keys, pointer,
/// scroll; Control-Option-Escape gives the keyboard back) and the toolbar
/// and state cards. The stream runs while the tab is shown; a tab hidden
/// for `hiddenGrace` ends its session and asks again when shown.
@MainActor
public final class MacScreenPane {
    public let model: MacScreenPaneModel
    public let view: MacScreenPaneView
    public var handlers = MacScreenPaneHandlers() {
        didSet { view.input.isLocalShortcut = handlers.isLocalShortcut }
    }

    /// How long a hidden tab keeps its stream (switching tabs back and forth stays live).
    public var hiddenGrace: Duration = .seconds(20)
    private let inputSink: MacScreenInputSink?
    private var visible = false
    private let hideTimer = DemandTimer(owner: "mac-screen.hidden-grace")
    /// The decoder of the current transport (one per session).
    private var decodeTask: Task<Void, Never>?, phaseTracking: CancellableTracking.Held? // the armed tracking of the session's phase
    private var retryWatch: Task<Void, Never>?
    /// The current transport's remote cursor (cap `cursor`) into the pane's one cursor.
    private var cursorTask: Task<Void, Never>?
    /// Asks the hub again, on its own, after a failure whose only sensible answer is yes
    /// (``MacScreenPaneModel/retriesOnItsOwn(_:)``): no Try Again or Reconnect button for it. Runs only while the tab shows.
    private let retry = AutoRetry(owner: "mac-screen.reconnect")
    /// A retry asked the hub: the next failure is its outcome.
    private var retryAttempting = false
    /// The retry stretch began with a stream that failed or dropped (a blip): it shows Reconnecting until the bound.
    private var retryQuiet = false
    /// The stretch's last failure, as its card said it then.
    private var retryFailure: MacScreenRetryCover?
    /// The current transport's clipboard sync (cap `clipboard.text`); nil until a session offers it.
    private var clipboardBridge: RemoteClipboardBridge?
    /// The recording a replay pane plays (``init(replay:name:preferences:)``); nil for a device's screen.
    private var replaySource: RemoteMovieReplaySource?
    /// The local session's server, for a window of this Mac (``init(local:window:name:preferences:)``); nil otherwise.
    let localHost: MacScreenLocalHost?
    /// An app pane's follow through relaunches and resizes (``MacScreenAppPaneFollow``); nil otherwise.
    var appPaneFollow: MacScreenAppPaneFollow?

    /// One of the user's devices from the device hub. Each stream is one
    /// approved session: `viewer` asks for it and hands its ticket's
    /// signaling to the session once; a dropped stream asks the hub again on its own
    /// while the tab shows, when that prompts nobody (``retry``).
    /// `viewerLook` fixes the look (the gallery and tests); nil follows the setting.
    public init(hubDevice viewer: MacScreenHubViewer, name: String, platform: DevicePlatform? = nil, preferences: ScreenPreferences,
                viewerLook: MacScreenViewerLook? = nil) {
        let session = MacScreenSession(title: name, preferences: preferences, signaling: { [weak viewer] in viewer?.takeSignaling() })
        model = MacScreenPaneModel(session: session, name: name, platform: platform, gate: .open, hub: viewer)
        localHost = nil
        model.viewerLookOverride = viewerLook
        // A quality or display change: the ticket admits once, so the hub gives a new session.
        session.restart = { [weak viewer] in
            guard let viewer, let scope = viewer.phase.streamingScope else { return }
            viewer.request(scope)
        }
        let sink = MacScreenInputSink(session: session)
        inputSink = sink
        view = MacScreenPaneView(model: model)
        view.input.sink = sink
        wire(session)
        viewer.startStream = { [weak self] in
            guard let self, let session = self.session else { return }
            connectSession(session)
        }
        viewer.stopStream = { [weak self] in
            guard let self, let session = self.session else { return }
            view.input.releaseKeyboard()
            if session.stream != nil || session.isReconnecting { session.disconnect() }
        }
        view.input.waitForClick()
        // Out of sight until the tab shows (`resume()`).
        retry.setInSight(false)
        retry.setAttempt { [weak self] in self?.retryNow() }
        observeRetry()
    }

    /// One of This Mac's windows alone, the app pane (``MacScreenLocalHost``; MacScreenPane+Local.swift).
    init(local: MacScreenLocalHost, window: UInt32?, name: String, preferences: ScreenPreferences) {
        let session = MacScreenSession(title: name, preferences: preferences, signaling: { [local] in local.makeSignaling() })
        model = MacScreenPaneModel(session: session, name: name, gate: .open)
        localHost = local
        let sink = MacScreenInputSink(session: session)
        inputSink = sink
        view = MacScreenPaneView(model: model)
        view.input.sink = sink
        wire(session)
        Self.prepareLocal(session, window: window, model: model, view: view)
        setUpFollow()
    }

    /// A recorded screen share played through this pane's decoder and presenter with no peer
    /// (`mac_screen.replay`, goal screen-share-viewer-present): `mac_screen.state` reads its
    /// Decode and Present as it would a live stream's. No hub, no input, nothing reconnects.
    init(replay source: RemoteMovieReplaySource, name: String, preferences: ScreenPreferences) {
        let session = MacScreenSession(title: name, preferences: preferences, signaling: { nil })
        model = MacScreenPaneModel(session: session, name: name, gate: .open)
        inputSink = nil
        localHost = nil
        replaySource = source
        view = MacScreenPaneView(model: model)
        wire(session)
        session.beginReplay(width: source.width, height: source.height)
        startDecoding(source) { [weak session] in session?.endReplay() }
    }

    /// A tab restored on an old pairing-link record: link pairing is no
    /// longer supported, so it says so (Close Tab, Open Screen Sharing).
    public init(unsupportedLink: Void) {
        model = MacScreenPaneModel(session: nil, name: L.t("macScreen.tab.homeTitle", "Screen Sharing"), gate: .unsupported)
        inputSink = nil
        localHost = nil
        view = MacScreenPaneView(model: model)
        view.chrome.actions.openHome = { [weak self] in self?.handlers.openHome() }
        view.chrome.actions.closeTab = { [weak self] in self?.handlers.closeTab() }
    }

    private func wire(_ session: MacScreenSession) {
        session.onTransport = { [weak self] transport in self?.decode(transport) }
        view.presenter.onFrameSize = { [weak self, weak session] size in
            guard let self else { return }
            // The decoded picture's size (it picks the video's filters); the video's pixel space
            // is the stream's, set by the pane's layout from `geometry`.
            view.video.setPicturePixels(size)
            session?.setStreamFrameSize(size)
            view.needsLayout = true
        }
        session.onStreamDisplays = { [weak self] sizes, current in
            self?.model.displays = sizes
            self?.model.currentDisplay = current
        }
        session.onStreamWindows = { [weak self] windows in
            self?.model.windows = windows
        }
        // Only a live screen takes the keyboard (no card shows: not unsupported,
        // connecting, waiting, failed or ended).
        view.input.onFocusChange = { [weak self] focused in
            guard let self else { return }
            if focused { clipboardBridge?.checkNow() }
            model.capturesKeyboard = focused && MacScreenPaneView.takesInput(gate: model.gate, card: model.liveCard, viewOnly: model.viewOnly,
                                                                                hasFrame: model.hasFrame,
                                                                                sessionConnected: model.session?.phase == .connected,
                                                                                stalled: model.session?.isStalled == true,
                                                                                reconnecting: model.session?.isReconnecting == true)
            handlers.keyboardChanged()
        }
        view.onInputGateChange = { [weak self] in self?.handlers.keyboardChanged() }
        let actions = view.chrome.actions
        actions.connect = { [weak self] in self?.reconnect() }
        actions.requestScope = { [weak self] scope in self?.model.hub?.request(scope) }
        actions.cancelRequest = { [weak self] in self?.model.hub?.cancel() }
        actions.disconnect = { [weak self] in self?.disconnectByPerson() }
        actions.closeTab = { [weak self] in self?.handlers.closeTab() }
        actions.openHome = { [weak self] in self?.handlers.openHome() }
        actions.signIn = { [weak self] in self?.handlers.signIn() }
        actions.openTerminal = { [weak self] command in self?.handlers.openTerminal(command) }
        actions.signInBackend = { [weak self] in self?.handlers.signInBackend }
        actions.selectDisplay = { [weak self] index in
            session.selectDisplay(index)
            self?.model.currentDisplay = index
            self?.model.currentWindow = nil
        }
        actions.selectWindow = { [weak self] id in
            session.selectWindow(id)
            self?.model.currentWindow = id
        }
        actions.setQuality = { quality in
            session.preferences.quality = quality
            session.applyQuality()
        }
        actions.toggleStats = { session.preferences.showStats.toggle() }
        actions.setMaxKbps = { kbps in
            session.preferences.maxKbps = kbps
            session.applyQuality()
        }
        actions.toggleStreamCursor = {
            session.preferences.showCursorInStream.toggle()
            session.applyQuality()
        }
        actions.refresh = { session.refresh() }
        actions.fullScreen = { [weak self] in self?.view.window?.toggleFullScreen(nil) }
        actions.sendKeys = { [weak self] shortcut in
            // A View Only session sends no input (the host would ignore it anyway).
            guard self?.model.viewOnly != true else { return }
            session.tap(shortcut.key, modifiers: shortcut.modifiers)
        }
        actions.focusScreen = { [weak self] in self?.focus() }
        actions.toggleRecording = { [weak self] in
            guard let self else { return }
            model.recording.toggle(device: model.name)
        }
        actions.showRecording = { [weak self] in self?.model.recording.showInFinder() }
        observePhase(session)
    }

    /// Decodes a new transport's video into the presenter; the first frame shows the picture.
    private func decode(_ transport: RemoteRdStreamTransport) {
        decodeTask?.cancel()
        model.hasFrame = false
        model.recording.attach(transport)
        clipboardBridge?.stop()
        clipboardBridge = nil
        if session?.offersClipboard == true {
            let bridge = RemoteClipboardBridge(channel: transport) { [weak self] in self?.model.viewOnly == false }
            bridge.start()
            clipboardBridge = bridge
        }
        startDecoding(transport)
        cursorTask?.cancel()
        view.cursor.setRemoteCursor(nil)
        let cursors = transport.cursorUpdates()
        // task-owner: this transport's cursor feed; ends with its stream or the next session's
        cursorTask = Task { [weak self] in
            for await cursor in cursors { self?.view.cursor.setRemoteCursor(cursor) }
        }
    }

    /// `source`'s video through the remote view decoder into the presenter, its frames counted on the session.
    /// `ended` runs on the main actor once the source finishes (a replay's file played out).
    private func startDecoding(_ source: any RemoteViewStreamSource, ended: (@MainActor () -> Void)? = nil) {
        let presenter = view.presenter
        let counter = MacScreenFrameCounter()
        session?.frameCounter = counter
        let deliver: @Sendable (RemoteDecodedFrame) -> Void = { [weak self] frame in
            // Whether the picture has content (`luma_variance` in mac-screens), read before the presenter has it.
            if counter.wantsLuma, let variance = MacScreenFrameLuma.variance(of: frame.pixelBuffer) {
                counter.sampledLuma(variance)
            }
            presenter.present(frame)
            // The stats and the first picture, without a main-actor hop per frame.
            guard counter.tick(frame: frame.frame, releasedAtNanos: frame.releasedAtNanos,
                                     decodedAtNanos: frame.decodedAtNanos) else { return }
            Task { @MainActor [weak self] in self?.framesShown(counter) }
        }
        let pipeline = RemoteDecodePipeline(source: source, deliver: deliver, presented: { counter.shown($0) })
        // task-owner: this source's decoder; ends with its stream or the next session's
        decodeTask = Task.detached(priority: .userInitiated) {
            await pipeline.run()
            if let ended, !Task.isCancelled { await ended() }
        }
    }

    private func framesShown(_ counter: MacScreenFrameCounter) {
        guard let session else { return }
        let count = counter.take()
        for _ in 0 ..< count { session.framePresented(size: view.video.framePixels) }
        session.framesCounted(counter)
        if !model.hasFrame {
            model.hasFrame = true
            view.needsLayout = true
        }
    }

    /// Follows the session's phase: the picture and the hub hear about a stall or a failure.
    private func observePhase(_ session: MacScreenSession) {
        phaseTracking = CancellableTracking.track {
            _ = session.phase
            _ = session.isStalled
        } onChange: { [weak self, weak session] in
            Task { @MainActor [weak self] in
                guard let self, let session else { return }
                if case .connected = session.phase {
                    model.everConnected = true
                } else {
                    model.hasFrame = false
                }
                switch session.phase {
                case .ended, .failed: model.recording.stop()
                default: break
                }
                model.hub?.streamStalled(session.isStalled)
                // A device hub stream that could not start, or dropped: the hub hears it too.
                if case let .failed(message, _) = session.phase, model.hub?.phase.streamingScope != nil {
                    model.hub?.streamFailed(stage: session.connectStage.name, message: message)
                }
                view.needsLayout = true
                handlers.keyboardChanged()
                followPhase(session)
                observePhase(session)
            }
        }.registration.held
    }

    public var session: MacScreenSession? { model.session }
    /// How the pane starts a connection (showing the tab, Connect, Try
    /// Again): the session's reconnect policy, which retries with backoff
    /// before the failed card shows (a relay often needs a few tries). A
    /// single `connect()` failed at once. Tests count the starts.
    var connectSession: @MainActor (MacScreenSession) -> Void = { $0.reconnect() }

    /// The screen's input surface; while a state shows, the default button of what shows it (Full Control on the
    /// Connect chooser): the card's, or look B's strip's, so the keyboard acts on the buttons on screen.
    public var focusTarget: NSView { view.chrome.keyButton ?? view.input.view }

    /// The tab is shown: a device tab with a scope waiting asks the hub.
    public func resume() {
        hideTimer.cancel()
        guard !visible else { return }
        visible = true
        // A device's tab asks the hub when shown with a scope waiting
        // (hidden past its grace mid-session, or opened unseen and not started yet).
        start()
        // A failure the pane retries itself: one attempt now, then the backoff while the tab shows.
        retry.setInSight(true)
    }

    /// A device tab with a scope waiting asks the hub now, shown or not: a person's open (or
    /// `macScreen.open --autoconnect`) starts its session even when its tab is not on screen.
    /// Only the picture waits for the tab to show; the hidden grace starts once it was shown and hidden.
    public func start() {
        if localHost != nil { return startLocal() }
        guard let hub = model.hub, hub.phase == .idle, let scope = hub.resumeScope else { return }
        hub.resumeScope = nil
        hub.request(scope)
    }

    /// The tab is hidden: the stream stays for `hiddenGrace`, then ends
    /// (pending reconnects too); showing the tab connects again.
    public func pause() {
        guard visible else { return }
        visible = false
        retry.setInSight(false)
        view.input.releaseKeyboard()
        hideTimer.schedule(after: hiddenGrace) { @MainActor [weak self] in
            guard let self, !visible else { return }
            model.hub?.endForHiddenTab()
        }
    }

    /// The tab closed: end the session now.
    public func close() {
        hideTimer.cancel()
        retry.stop()
        retry.setInSight(false)
        model.recording.stop()
        decodeTask?.cancel()
        replaySource?.stop()
        retryWatch?.cancel()
        cursorTask?.cancel()
        visible = false
        if let hub = model.hub, hub.phase != .idle {
            // The hub hears why first, then the stream closes.
            let session = self.session
            hub.disconnect(reason: .viewerDisconnected, closingTab: true) { session?.close() }
        } else {
            session?.close()
        }
        localHost?.stop()
        appPaneFollow?.stop()
        handlers.keyboardChanged()
    }

    #if DEBUG
    /// DEV builds (Settings > Development > Relay Only): TURN relay only from
    /// now on. A ticket admits once: a running stream asks the hub for a new
    /// session on the new path.
    public func setRelayOnly(_ on: Bool) {
        guard let session, session.relayOnly != on else { return }
        session.relayOnly = on
        model.relayOnly = on
        if let hub = model.hub, let scope = hub.phase.streamingScope { hub.request(scope) }
    }
    #endif

    public func focus() {
        guard let window = view.window else { return }
        window.makeFirstResponder(focusTarget)
    }

    private func reconnect() {
        guard let hub = model.hub else { return }
        hub.request(MacScreenHubViewer.scopeToRequest(last: hub.lastScope, access: hub.accessToHost))
    }

    // MARK: Retry

    /// Follows the state card and the retry: a failure the pane answers itself starts or continues the retry, a live
    /// picture ends it, anything else (a person's choice, a prompt on the host) stops it.
    private func observeRetry() {
        retryWatch?.cancel()
        retryWatch = Task { [weak self] in
            let changes = ObservationStream { [weak self] () -> [Bool] in
                guard let self else { return [] }
                return [model.retriesOnItsOwn(model.stateCard), retry.isFailing, retry.showsNotice]
            }
            for await _ in changes {
                guard let self else { return }
                syncRetry()
            }
        }
    }

    private func syncRetry() {
        let state = model.stateCard
        if let state, model.retriesOnItsOwn(state) {
            // The first failure of a stretch, or the outcome of a retry's attempt (never a redraw of the same failure).
            if retryAttempting || !retry.isFailing {
                if !retry.isFailing {
                    if case .hubRefused = state { retryQuiet = false } else { retryQuiet = true }
                }
                retryAttempting = false
                retry.failed()
            }
            retryFailure = MacScreenRetryCover(card: state, detail: MacScreenCardView.stateFailedDetail(state, model))
        } else if let state, state.isAttemptInFlight, retry.isFailing {
            // An attempt is under way: the cover stays.
        } else {
            retryAttempting = false
            retryFailure = nil
            if retry.isFailing {
                // A live picture ends the stretch; anything else is the person's to answer.
                if state == nil { retry.succeeded() } else { retry.stop() }
            }
        }
        var cover: MacScreenRetryCover?
        if retry.isFailing, let failure = retryFailure {
            cover = retryQuiet && !retry.showsNotice
                ? MacScreenRetryCover(card: .connecting(reconnecting: model.everConnected), detail: "") : failure
        }
        if model.retryCover != cover { model.retryCover = cover }
    }

    /// The retry's attempt: ask the hub again for what the failure was asking for.
    private func retryNow() {
        guard let hub = model.hub, let state = model.stateCard, model.retriesOnItsOwn(state) else { return }
        retryAttempting = true
        if case let .hubRefused(_, requested) = state { hub.request(requested) } else { reconnect() }
    }

    /// The viewer toolbar or a targeted Stop Viewing action ends this session.
    public func disconnectByPerson() {
        view.input.releaseKeyboard()
        model.hub?.disconnect(reason: .viewerDisconnected)
    }
}

/// The pane's view: toolbar on top, the fitted screen and its input surface
/// below, a state card over the screen while there is no picture.
public final class MacScreenPaneView: NSView {
    let video = RemoteVideoView()
    /// The remote view presenter the decoded frames go to.
    let presenter = RemoteFramePresenters().make(.metal)
    let input = RemoteInputSurface()
    var capture: NSView { input.view }
    /// One cursor: the local pointer wears the remote shape; the overlay only where they differ.
    private(set) lazy var cursor = input.cursorCoordinator(video: video)
    let chrome: MacScreenChromeHost
    private let model: MacScreenPaneModel
    /// Under the picture when its look gives it a shadow.
    private static let pictureShadowActions: [String: any CAAction] = ["bounds": NSNull(), "position": NSNull(), "cornerRadius": NSNull(), "shadowPath": NSNull(), "hidden": NSNull()]; let pictureShadow = CALayer()
    /// Over the picture while a card shows, when the look dims it (``MacScreenViewerStyle/cardVeilOpacity``).
    private let veil = MacScreenVeilView()
    private var style: MacScreenViewerStyle { model.viewerLook.style }
    /// The toolbar's own height at the pane's width (a floating toolbar uses its capsule's width).
    var toolbarHeight: CGFloat { style.statusStrip ? MacScreenStatusStrip.height : chrome.toolbar.height(for: toolbarFrame(height: false).width) }
    /// The room the toolbar takes from the screen: all of it in a top bar, none when it floats over the picture.
    var reservedToolbarHeight: CGFloat { style.toolbarPlacement == .topBar ? toolbarHeight : 0 }

    /// Where the toolbar sits: the full-width bar on top, or a capsule centered over the picture.
    func toolbarFrame(height measured: Bool = true) -> CGRect {
        let style = style
        switch style.toolbarPlacement {
        case .topBar:
            return CGRect(x: 0, y: 0, width: bounds.width, height: measured ? toolbarHeight : 0)
        case .floating:
            let width = max(0, min(bounds.width - style.toolbarInset * 2, chrome.toolbar.floatingWidth))
            let height = measured ? chrome.toolbar.height(for: width) : 0
            return CGRect(x: (bounds.width - width) / 2, y: style.toolbarInset, width: width, height: height)
        }
    }

    init(model: MacScreenPaneModel) {
        self.model = model
        chrome = MacScreenChromeHost(model: model)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        pictureShadow.backgroundColor = NSColor.black.cgColor
        pictureShadow.shadowColor = ThemeTokens.unresolved.shadow.cgColor
        pictureShadow.shadowOpacity = 0.4; pictureShadow.shadowRadius = 24
        pictureShadow.shadowOffset = CGSize(width: 0, height: 8); pictureShadow.isHidden = true
        pictureShadow.actions = Self.pictureShadowActions
        layer?.addSublayer(pictureShadow)
        video.install(presenter)
        video.scaling = .fit
        // The video stays first (the gallery draws its picture there); the look's overlay sits under the toolbar and card.
        for view in [video, capture, veil, chrome.overlay, chrome.toolbar, chrome.card] as [NSView] { addSubview(view) }
        input.geometry = { [weak self] in self?.geometry }
        syncInputGate()
        observe()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override var isFlipped: Bool { true }

    /// The screen area: everything under the toolbar.
    var screenRect: CGRect {
        let reserved = reservedToolbarHeight
        return CGRect(x: 0, y: reserved, width: bounds.width, height: max(0, bounds.height - reserved))
    }

    /// Where the streamed display sits (aspect fit), for the input surface and the cursor: in
    /// stream pixels (the welcome's size), so a smaller picture from the host's resolution
    /// ladder (`video.scaled`) fills the same rect and input keeps its pixels. Before a
    /// welcome size, the decoded picture's size.
    var geometry: RemoteViewGeometry? {
        guard let session = model.session else { return nil }
        let geometry = RemoteViewGeometry(streamPixels: session.streamSize, picturePixels: session.frameSize, bounds: capture.bounds,
                                          backingScale: window?.backingScaleFactor ?? 2, scaling: .fit)
        guard geometry.framePixels.width >= 1, geometry.framePixels.height >= 1 else { return nil }
        return geometry
    }

    public override func layout() {
        super.layout()
        let style = style
        chrome.toolbar.frame = toolbarFrame()
        capture.frame = screenRect
        onScreenSize?(screenRect.size)
        layer?.backgroundColor = style.backdrop.color(chrome.toolbar.colors).cgColor
        // Auto streams at the pane's size; the next session (Connect, a quality change) reads it.
        let pixels = Int((screenRect.width * (window?.backingScaleFactor ?? 2)).rounded(.up))
        if pixels > 0, let session = model.session, session.paneWidthPixels != pixels { session.paneWidthPixels = pixels }
        if let geometry {
            // The video's pixel space (cursor overlay) is the stream's, as input's is.
            if video.framePixels != geometry.framePixels { video.setFramePixels(geometry.framePixels) }
            video.frame = geometry.imageRect.offsetBy(dx: capture.frame.minX, dy: capture.frame.minY)
        } else {
            video.frame = .zero
        }
        if video.layer?.cornerRadius != style.pictureCornerRadius { video.layer?.cornerRadius = style.pictureCornerRadius }
        if video.layer?.cornerCurve != .continuous { video.layer?.cornerCurve = .continuous }
        let hideShadow = !style.pictureShadow || video.frame.isEmpty, prevShadowBounds = pictureShadow.bounds, prevShadowRadius = pictureShadow.cornerRadius; if pictureShadow.isHidden != hideShadow { pictureShadow.isHidden = hideShadow }
        if prevShadowRadius != style.pictureCornerRadius { pictureShadow.cornerRadius = style.pictureCornerRadius }; if pictureShadow.frame != video.frame { pictureShadow.frame = video.frame }
        let pb = pictureShadow.bounds, pr = min(max(style.pictureCornerRadius, 0), min(pb.width, pb.height) / 2)
        if hideShadow || pb.width <= 0 || pb.height <= 0 { if pictureShadow.shadowPath != nil { pictureShadow.shadowPath = nil } } else if pictureShadow.shadowPath == nil || prevShadowBounds != pb || prevShadowRadius != style.pictureCornerRadius { pictureShadow.shadowPath = CGPath(roundedRect: pb, cornerWidth: pr, cornerHeight: pr, transform: nil) }
        cursor.update()
        chrome.overlay.place(picture: video.frame, toolbar: chrome.toolbar.frame, in: bounds)
        let showsCard = chrome.layoutStatusStrip(style, in: self) && !model.isQuietOutage
        chrome.card.isHidden = !showsCard
        capture.isHidden = model.gate != .open
        if showsCard {
            let size = chrome.card.fittingSize
            let area = screenRect
            chrome.card.frame = CGRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                                       width: size.width, height: size.height).integral
        }
        veil.isHidden = !showsCard || style.cardVeilOpacity <= 0 || video.frame.isEmpty
        if !veil.isHidden {
            veil.frame = screenRect
            veil.layer?.backgroundColor = style.backdrop.color(chrome.toolbar.colors).withAlphaComponent(style.cardVeilOpacity).cgColor
        }
    }

    /// Input goes to the other Mac only while the screen has a current live frame.
    /// A hidden reconnect card must not make a stale frame interactive; turning
    /// the mode off also releases any held host keys through the input controller.
    func syncInputGate() {
        let live = Self.takesInput(gate: model.gate, card: model.liveCard, viewOnly: model.viewOnly,
                                   hasFrame: model.hasFrame,
                                   sessionConnected: model.session?.phase == .connected,
                                   stalled: model.session?.isStalled == true,
                                   reconnecting: model.session?.isReconnecting == true)
        input.controlMode = live
        input.acceptsPointer = live
        let captures = input.hasKeyboard
        if model.capturesKeyboard != captures { model.capturesKeyboard = captures }
        onInputGateChange?()
    }

    /// Tells the session how fast this window's display refreshes (nil: no
    /// screen, the last rate stays), so the Mac can stream at up to 120 fps
    /// on a ProMotion display.
    func reportDisplayRefresh(_ fps: Int?) {
        #if DEBUG
        let fps = debugDisplayFrameRate ?? fps
        #endif
        guard let fps, fps > 0, let session = model.session, session.displayMaximumFrameRate != fps else { return }
        session.displayMaximumFrameRate = fps
    }

    #if DEBUG
    /// DEV builds (`debug.mac_screen` `display_fps`): the refresh rate this
    /// pane reports instead of its display's, to check the 120 fps path from
    /// a viewer whose display is 60 Hz. Nil reports the display's own again.
    var debugDisplayFrameRate: Int? {
        didSet { reportDisplayRefresh(window?.screen?.maximumFramesPerSecond) }
    }
    #endif

    /// Follows the window's display: moving to another display, or a
    /// display's mode changing (ProMotion on or off), reports its rate again.
    /// Out of a window, nothing is watched.
    private var displayWatch: [Task<Void, Never>] = []

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for task in displayWatch { task.cancel() }
        displayWatch = []
        guard let window else { return }
        reportDisplayRefresh(window.screen?.maximumFramesPerSecond)
        // Any window's screen change: reporting this window's rate again is a no-op when it did not change.
        // The tasks hold neither the view nor the window; a closed pane's task ends at the next notification.
        displayWatch = [NSWindow.didChangeScreenNotification, NSApplication.didChangeScreenParametersNotification].map { name in
            Task { @MainActor [weak self] in
                for await _ in NotificationCenter.default.notifications(named: name) {
                    guard let self else { return }
                    reportDisplayRefresh(self.window?.screen?.maximumFramesPerSecond)
                }
            }
        }
    }

    /// The input gate was synced (the pane tells the system shortcut tap).
    var onInputGateChange: (() -> Void)?
    /// The screen area's size (points) at each layout (an app pane's window follows it).
    var onScreenSize: ((CGSize) -> Void)?

    #if DEBUG
    /// Where the picture sits in the pane, for `debug.mac_screen`.
    public var debugVideoFrame: CGRect { video.frame }
    #endif

    private var tracking: CancellableTracking.Held? // the armed tracking below; ends with the view
    /// Lays out again when the chrome's state changes the card or the picture.
    private func observe() {
        tracking = CancellableTracking.track {
            _ = model.card
            _ = model.session?.isStalled
            _ = model.session?.streamSize
            _ = model.gate
            _ = model.hasFrame
            _ = model.viewOnly
            _ = model.viewerLook
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.needsLayout = true
                // The card came or went: input follows at once, not on the next layout.
                self?.syncInputGate()
                self?.observe()
            }
        }.registration.held
    }
}
