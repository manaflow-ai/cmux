public import AppKit
public import CmuxRemoteLayerWire

/// One independent pane, including its context, input, layout and deferred replies.
@MainActor
public final class RemoteLayerSurface {
    public typealias Theme = RemoteLayerHelper.Theme
    public let view: NSView
    /// The tab this pane is, in cmux: the same after the helper restarts, after cmux relaunches and when the closed tab
    /// is reopened, and new for each new tab. Nil when the tab has no lasting identity, or from an older cmux.
    public internal(set) var instance: String?
    /// The tab's `cmux://tab/` link: opening it shows the tab, and reopens it when it is closed. Nil as ``instance``.
    public internal(set) var link: URL?
    /// What cmux keeps for this tab (``RemoteLayerStorage``). It holds the saved values from ``init(view:open:)`` on, or,
    /// made without the `open`, as the factory returns.
    public let storage: RemoteLayerStorage
    let shared: SharedStorage
    /// The pane's look changed (and once when cmux connects). The app's `NSApp.appearance` already follows it.
    public var onTheme: ((Theme) -> Void)?
    /// The pane got or lost cmux's keyboard.
    public var onFocus: ((Bool) -> Void)?
    /// The pane's size changed, in points (the view is already resized). Runs inside the commit that shows the new
    /// size, so what it changes shows in the same frame: keep it short (cmux shows that frame together with its own
    /// only when the commit comes in time, a frame at most).
    public var onResize: ((NSSize) -> Void)?
    /// cmux started resizing the pane (true, at its first new size) or stopped (false, once the size held still for
    /// 0.15 s). The views get AppKit's live resize meanwhile too (`inLiveResize`, `viewWillStartLiveResize`). Draw
    /// cheaply in between (a placeholder for expensive content, no animations): each frame of a resize shows in step
    /// with cmux's only when the view draws it in time.
    public var onLiveResize: ((Bool) -> Void)?
    /// What the pane shows beyond the view while the view has not caught up with a larger pane (the first frames of a
    /// live resize, when the view draws slower than cmux), and what glass in the view samples where nothing of the view is
    /// under it. Nil: clear, so what cmux draws under the pane shows (PROTOCOL.md, "The pane's background").
    public var backgroundColor: NSColor? {
        didSet { paintCanvas() }
    }
    public internal(set) var theme: Theme?
    private(set) var drawingPaused = true
    private var emit: ((RemoteLayerMessage) -> Void)?
    let window: RemoteLayerWindow
    /// The window's content: the canvas, whose top left is the pane's. The pane's size is the stage's, at the canvas's
    /// top left, with the view in it.
    let canvas = NSView()
    let stage: RemoteLayerContentView
    /// The screen the canvas was sized for and its size: the same while the pane resizes on that screen.
    var canvasFit: (screen: NSRect?, size: NSSize)?
    /// cmux places a canvas larger than the pane (`hello.canvas`); else the window is the pane's size.
    var canvasPlaced = false
    var liveResizeGeneration = 0
    let input: RemoteLayerInput
    let accessibility: RemoteLayerAccessibility
    var drag: RemoteLayerDragSession?
    var sentContext: UInt32 = 0
    /// The pane's size is drawn and committed on this connection (``apply(_:live:)``). Until then the context is not
    /// named: it holds the size the helper started at. Named from the layout inside the first resize, it reached cmux
    /// before that resize's commit, and cmux showed a small picture in the pane's corner for the frames the first draw
    /// took (4 frames of a map helper, 2026-12-17).
    var sizeCommitted = false
    var lastTextState: RemoteLayerMessage.TextState?
    var accessibilityPending = false
    /// Tells the helper when AppKit enters and leaves a tracking loop (``RemoteLayerInput/tracking``).
    var trackingLoops: RemoteLayerTrackingLoops?
    /// Tells cmux after each commit, so its window shows the helper's new picture (``RemoteLayerFrameSignal``).
    var frameSignal: RemoteLayerFrameSignal?
    /// Where cmux sends resize fences for this connection (nil: none, the pane resizes without waiting).
    var fenceInbox: RemoteLayerFenceInbox?
    /// The newest geometry not applied yet: a burst of them (a live resize) is applied once, at its newest.
    var pendingGeometry: RemoteLayerMessage.Geometry?
    /// Until when the accessibility tree waits: 0.15 seconds after the last resize.
    var resizeQuiet: DispatchTime?
    /// Pointer motion not replayed yet (``RemoteLayerMotionBurst``).
    var motion = RemoteLayerMotionBurst()
    /// When the accessibility tree was last sent (``RemoteLayerAccessibilityPacing``).
    var accessibilitySent: DispatchTime?

    /// `open`: what the factory got. With it, ``instance``, ``link`` and the saved values of ``storage`` are there at
    /// once, for the factory to show; without it they come as the factory returns, before anything is drawn.
    public convenience init(view: NSView, open: RemoteLayerMessage.SurfaceOpen? = nil) {
        self.init(view: view, storage: RemoteLayerStorage(scope: .instance), shared: SharedStorage(), open: open)
    }

    init(view: NSView, storage: RemoteLayerStorage, shared: SharedStorage, open: RemoteLayerMessage.SurfaceOpen?) {
        self.view = view
        self.storage = storage
        self.shared = shared
        window = RemoteLayerWindow(size: NSSize(width: 400, height: 300))
        input = RemoteLayerInput(window: window)
        accessibility = RemoteLayerAccessibility(window: window)
        stage = RemoteLayerContentView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        stage.autoresizingMask = [.minYMargin]
        canvas.frame = stage.frame
        canvas.wantsLayer = true
        stage.wantsLayer = true
        view.frame = stage.bounds
        view.autoresizingMask = [.width, .height]
        stage.addSubview(view)
        Self.fill(stage, with: view)
        canvas.addSubview(stage)
        window.contentView = canvas
        window.initialFirstResponder = view
        stage.onChange = { [weak self] in self?.contentChanged() }
        input.hover.onCursor = { [weak self] in self?.send(.cursor($0)) }
        if let open { take(open) }
    }

    /// A view that lays itself out with constraints (`translatesAutoresizingMaskIntoConstraints` off) ignores its
    /// autoresizing mask, so nothing sized it to the pane: a browser's (the pane app campaign, 06-browser) collapsed to
    /// its toolbar, at the pane's bottom, and its web view had no height. Such a view is pinned to the pane's edges.
    static func fill(_ stage: NSView, with view: NSView) {
        guard !view.translatesAutoresizingMaskIntoConstraints else { return }
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: stage.leadingAnchor), view.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            view.topAnchor.constraint(equalTo: stage.topAnchor), view.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
        ])
    }


    func bind(_ emit: @escaping (RemoteLayerMessage) -> Void) {
        self.emit = emit
        sentContext = 0
        sizeCommitted = false
        lastTextState = nil
        accessibilitySent = nil
        pause(false)
        storage.connect(emit)
        if let title { send(.title(.init(text: title))) }
        if badge > 0 { send(.badge(.init(count: badge))) }
    }

    func close() {
        storage.flush()
        storage.disconnect()
        emit = nil
        fenceInbox = nil
        pause(true)
        window.hostActive = false
        window.hostFocused = false
        window.orderOut(nil)
    }

    func pause(_ paused: Bool) {
        guard paused != drawingPaused else { return }
        drawingPaused = paused
        if paused { window.hideKeepingFocus(stage) } else { stage.isHidden = false }
        if paused {
            // The loop's end callback dies with its observer: a menu still open when the pane hides would otherwise
            // leave hover frozen and keys raw after the pane shows again.
            trackingLoops = nil
            input.tracking = false
            frameSignal = nil
            pendingGeometry = nil
            motion = RemoteLayerMotionBurst()
            endLiveResize()
            return
        }
        // Entering and leaving a tracking loop updates the text state, so cmux sends keys raw while a menu is open.
        trackingLoops = RemoteLayerTrackingLoops { [weak self] tracking in
            guard let self else { return }
            input.tracking = tracking
            contentChanged()
        }
        // After each pass's commit, at most once a refresh of the pane's screen: cmux commits its window then, or the
        // window server would not show this one. The send is a write on this thread; it never wakes the run loop, so it
        // cannot keep it from sleeping.
        frameSignal = RemoteLayerFrameSignal(interval: { [weak self] in
            self?.window.screen?.minimumRefreshInterval ?? 1.0 / 120
        }, trace: { [weak self] in RemoteLayerLatencyTrace(pane: self?.sentContext ?? 0) }) { [weak self] in
            guard let self, !self.drawingPaused else { return }
            self.send(.frame)
        }
        if window.isVisible { refreshKeyState() }
    }

    func send(_ message: RemoteLayerMessage) { emit?(message) }

    /// The helper serving this surface, which sends its links to cmux (``open(_:background:)``); set when it opens.
    weak var linkHelper: RemoteLayerHelper?

    /// Whether this surface reaches cmux now (a pane is connected and showing it).
    var isConnected: Bool { emit != nil }

    /// The tab's title the helper set last (nil: none, the tab shows ``name``): each pane that connects gets it, so a
    /// title set before ``run()`` or between panes is not lost.
    public private(set) var title: String?

    /// Sets the tab's title (an empty string goes back to ``name``). Callable any time, before ``run()`` too.
    public func setTitle(_ text: String) {
        title = text
        send(.title(.init(text: text)))
    }

    /// The count on this pane's tab (0: none), as set last: a pane that connects again gets it.
    public private(set) var badge = 0

    /// Shows `count` on this pane's tab and adds it to the helper's row in Settings > Helper Apps; 0 or less clears
    /// it. Callable any time.
    public func setBadge(_ count: Int) {
        badge = max(count, 0)
        send(.badge(.init(count: badge)))
    }

    /// Clears this pane's badge: ``setBadge(_:)`` with 0.
    public func clearBadge() { setBadge(0) }

    /// Posts a notification through cmux on this pane's tab (``RemoteLayerHelper/notify(title:body:)``).
    /// - Returns: false when the pane is not connected: nothing was sent or kept.
    @discardableResult
    public func notify(title: String, body: String = "") -> Bool {
        guard emit != nil else { return false }
        send(.notify(.init(title: title, body: body)))
        return true
    }

    /// The view changed on its own, not from cmux's input or a layout pass (a timer fired, work finished, a menu
    /// opened): cmux gets the accessibility tree and the text state again, so VoiceOver and the keyboard see the
    /// change. Input and layout already do this; call it for the rest. Cheap to call often: it sends only what changed.
    public func contentDidChange() {
        contentChanged()
    }

    /// Reports a problem; cmux shows `message` over the pane, and with `fatal` ends the helper.
    public func report(_ message: String, fatal: Bool = false) {
        send(.error(.init(message: message, fatal: fatal)))
    }

    func handle(_ message: RemoteLayerMessage) {
        if storage.handle(message) { return }
        if drawingPaused {
            switch message {
            case .geometry, .snapshot: return
            default: break
            }
        }
        if case .geometry(var geometry) = message {
            // Applied after the rest of this read: a live resize sends a geometry per frame, and a helper that falls
            // behind draws only the newest one. It carries the burst's newest fence, so the one commit that draws it
            // shows cmux's frames held on every fence of the burst.
            if pendingGeometry == nil {
                DispatchQueue.main.async { [weak self] in self?.applyPendingGeometry() }
            }
            if geometry.fence == nil { geometry.fence = pendingGeometry?.fence }
            pendingGeometry = geometry
            return
        }
        // Anything else sees the pane's newest size first (input coordinates are relative to it).
        applyPendingGeometry()
        if case .mouse(let mouse) = message, RemoteLayerMotionBurst.isMotion(mouse) {
            // Replayed after the rest of this read and the reads already waiting, at the newest point.
            let (first, starts) = motion.hold(mouse)
            if let first { replay(first) }
            if starts { DispatchQueue.main.async { [weak self] in self?.replayPendingMotion() } }
            return
        }
        // Anything else (a click, a key, a scroll) comes after the motion before it.
        replayPendingMotion()
        switch message {
        case .hello(let hello):
            window.hostActive = hello.active
            window.hostFocused = hello.focused
            canvasPlaced = hello.canvas == true
            canvasFit = nil
            apply(hello.geometry, live: false)
            input.hover.refreshTrackingAreas(all: true)
            apply(hello.appearance)
            window.orderFront(nil)
            window.makeFirstResponder(view.acceptsFirstResponder ? view : window.initialFirstResponder)
            contentChanged()
        case .appearance(let appearance):
            apply(appearance)
        case .focus(let focus):
            window.hostFocused = focus.focused
            refreshKeyState()
            onFocus?(focus.focused)
        case .activation(let activation):
            window.hostActive = activation.active
            refreshKeyState()
        case .mouse(let mouse):
            let trace = RemoteLayerLatencyTrace(pane: sentContext)
            trace.mark("helper.recv", seq: mouse.seq)
            input.mouse(mouse)
            trace.mark("helper.posted", seq: mouse.seq)
            acknowledge(mouse.seq)
        case .scroll(let scroll):
            input.scroll(scroll)
            acknowledge(scroll.seq)
        case .gesture(let gesture):
            input.gesture(gesture)
            acknowledge(gesture.seq)
        case .key(let key):
            input.key(key)
            acknowledge(key.seq)
        case .text(let text):
            input.text(text)
            acknowledge(text.seq)
        case .edit(let edit):
            input.edit(edit)
            acknowledge(edit.seq)
        case .drag(let drag):
            handleDrag(drag)
            acknowledge(drag.seq)
        case .accessibilityAction(let action):
            accessibility.perform(action)
            acknowledge(action.seq)
        case .ping(let ping):
            acknowledge(ping.seq)
        case .snapshot(let request):
            send(.picture(picture(id: request.id)))
        default: break
        }
    }

    /// Replays the newest pointer motion of a burst; its ack covers the ones it stood for (acks count up to their seq).
    private func replayPendingMotion() {
        if let pending = motion.take() { replay(pending) }
    }

    private func replay(_ mouse: RemoteLayerMessage.Mouse) {
        input.mouse(mouse)
        acknowledge(mouse.seq)
    }

    /// Input `seq` is handled: the ack follows the events the input caused (AppKit handles posted mouse events on the
    /// next turns of the run loop), so cmux counts the helper busy until then.
    private func acknowledge(_ seq: UInt64) {
        DispatchQueue.main.async { [weak self] in
            // The state the input left first (a click that moved focus off a text field), then the ack: cmux reads
            // the text state when it routes the next key, and the next key may follow the ack at once.
            self?.contentChanged()
            self?.send(.ack(.init(seq: seq)))
        }
    }

    /// Your own picture of the view for cmux's screenshots of its window, for content AppKit's drawing does not
    /// capture (Metal, video, layers with raw contents). Nil, or no hook: the view as AppKit draws it.
    public var onPicture: (() -> CGImage?)?

}
