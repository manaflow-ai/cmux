public import AppKit
import CmuxRemoteLayerWire
import Darwin

/// A helper's side of an any-content pane: give it an `NSView` and call ``run()``. The view draws in a window nobody
/// sees; cmux shows that window's Core Animation context in its pane and sends the pane's input here, where it is
/// replayed on the view as AppKit would deliver it (PROTOCOL.md).
///
/// ```swift
/// let helper = RemoteLayerHelper(name: "Color Picker", view: PickerView())
/// helper.onTheme = { theme in picker.tint = theme.accentColor }
/// helper.run()
/// ```
///
/// How the helper meets cmux:
/// - cmux started it (`remoteLayer.open {path}`, or Start in a pane restored after a relaunch): the connection is the
///   descriptor `CMUX_REMOTE_LAYER_FD` names.
/// - It started on its own: it listens on the Unix socket `CMUX_REMOTE_LAYER_LISTEN` (or `--listen PATH`) names, and
///   cmux connects to it (`remoteLayer.open {socket}`). One pane at a time; when the pane closes it waits for the next.
@MainActor
public final class RemoteLayerHelper {
    /// Whether the process that connected to a listening helper, by the kernel's audit token for it (`LOCAL_PEERTOKEN`,
    /// taken at its `connect`), may reach the helper (``start(listen:admitting:)``). Asked off the main thread, once the
    /// process is known to run as this user.
    public typealias Admission = @Sendable (audit_token_t) -> Bool

    /// cmux's look, as the pane around the view has it.
    public struct Theme: Equatable, Sendable {
        public var isDark: Bool
        public var background: NSColor
        public var foreground: NSColor
        public var accentColor: NSColor
    }

    public let name: String
    public let view: NSView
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
    /// live resize, when the view draws slower than cmux). Nil: the pane's background (``Theme/background``).
    public var backgroundColor: NSColor? {
        didSet { paintCanvas() }
    }
    /// A pane connected (true) or closed (false).
    public var onConnection: ((Bool) -> Void)?
    /// A tooltip of the view's showed over the pane (its words), or went (nil).
    public var onTooltip: ((String?) -> Void)?
    public private(set) var theme: Theme?

    private let window: RemoteLayerWindow
    /// The window's content: the canvas, whose top left is the pane's. The pane's size is the stage's, at the canvas's
    /// top left, with the view in it.
    private let canvas = NSView()
    private let stage: RemoteLayerContentView
    /// The screen the canvas was sized for and its size: the same while the pane resizes on that screen.
    private var canvasFit: (screen: NSRect?, size: NSSize)?
    /// cmux places a canvas larger than the pane (`hello.canvas`); else the window is the pane's size.
    private var canvasPlaced = false
    private var liveResizeGeneration = 0
    private let input: RemoteLayerInput
    private let accessibility: RemoteLayerAccessibility
    /// The popovers, sheets and alerts the view opens, kept over the pane (``RemoteLayerOverlays``).
    private let overlays: RemoteLayerOverlays
    /// The tooltips of the view under the pointer, and the window they show in (``RemoteLayerTooltips``).
    private let tooltips: RemoteLayerTooltips
    private let tooltipPanel = RemoteLayerTooltipPanel()
    private var channel: RemoteLayerMainChannel?
    private var drag: RemoteLayerDragSession?
    private var listening: RemoteLayerListener?
    private var sentContext: UInt32 = 0
    private var lastTextState: RemoteLayerMessage.TextState?
    private var accessibilityPending = false
    /// Tells the helper when AppKit enters and leaves a tracking loop (``RemoteLayerInput/tracking``).
    private var trackingLoops: RemoteLayerTrackingLoops?
    /// Tells cmux after each commit, so its window shows the helper's new picture (``RemoteLayerFrameSignal``).
    private var frameSignal: RemoteLayerFrameSignal?
    /// Where cmux sends resize fences for this connection (nil: none, the pane resizes without waiting).
    private var fenceInbox: RemoteLayerFenceInbox?
    /// The newest geometry not applied yet: a burst of them (a live resize) is applied once, at its newest.
    private var pendingGeometry: RemoteLayerMessage.Geometry?
    /// Until when the accessibility tree waits: 0.15 seconds after the last resize.
    private var resizeQuiet: DispatchTime?
    /// Pointer motion not replayed yet (``RemoteLayerMotionBurst``).
    private var motion = RemoteLayerMotionBurst()
    /// When the accessibility tree was last sent (``RemoteLayerAccessibilityPacing``).
    private var accessibilitySent: DispatchTime?

    public init(name: String, view: NSView) {
        if !RemoteLayerApplication.adopt(RemoteLayerApplication.shared) {
            FileHandle.standardError.write(Data("\(name): the app's own NSApplication subclass is kept; it draws as an inactive app in cmux\n".utf8))
        }
        // Before the view's scroll views pick how they scroll.
        RemoteLayerScrolling.useMainThreadScrolling()
        self.name = name
        self.view = view
        window = RemoteLayerWindow(size: NSSize(width: 400, height: 300))
        input = RemoteLayerInput(window: window)
        accessibility = RemoteLayerAccessibility(window: window)
        let stage = RemoteLayerContentView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        self.stage = stage
        overlays = RemoteLayerOverlays(pane: window) { [weak stage] in
            guard let stage, let window = stage.window else { return .zero }
            return window.convertToScreen(stage.convert(stage.bounds, to: nil))
        }
        // Before the view adds its tooltip rects (a layout pass, later): they are recorded as they are added.
        let source = RemoteLayerTooltipSource()
        tooltips = RemoteLayerTooltips(resolve: { source.tooltip(in: $0, at: $1) }, present: { _, _ in })
        input.overlays = overlays
        input.tooltips = tooltips
        accessibility.extraRoots = { [weak overlays] in overlays?.contentViews ?? [] }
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
        overlays.onChange = { [weak self] in self?.overlaysChanged() }
        tooltips.present = { [weak self] hit, pointer in
            guard let self else { return }
            if let hit { tooltipPanel.show(hit.text, pointer: pointer) } else { tooltipPanel.hide() }
            onTooltip?(hit?.text)
        }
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

    /// Runs the helper until cmux ends it (a launched helper) or forever (a listening one). Never returns.
    public func run() -> Never {
        guard start() else {
            FileHandle.standardError.write(Data("\(name): start me from cmux (CMUX_REMOTE_LAYER_FD), or pass --listen PATH\n".utf8))
            exit(64)
        }
        NSApplication.shared.run()
        exit(0)
    }

    /// Starts the helper in an app that runs its own event loop (an app that is also cmux's helper, such as another
    /// cmux): ``run()`` without the loop. It listens at `listen` when given, else connects as ``run()`` does: to cmux
    /// by `CMUX_REMOTE_LAYER_FD`, or it listens at `CMUX_REMOTE_LAYER_LISTEN` or `--listen PATH`. False, and nothing
    /// started, when there is neither. Call once, on the main thread.
    ///
    /// Listening, it takes any process of this user by default (the socket is the user's alone). With `admits`, only
    /// one `admits` takes, such as a process running the code of the one app that may show this one; it closes any
    /// other connection, and takes none other while it asks.
    @discardableResult
    public func start(listen listenPath: String? = nil, admitting admits: Admission? = nil) -> Bool {
        let environment = ProcessInfo.processInfo.environment
        let arguments = CommandLine.arguments
        let fd = listenPath == nil ? environment["CMUX_REMOTE_LAYER_FD"].flatMap { Int32($0) } : nil
        let path = listenPath ?? environment["CMUX_REMOTE_LAYER_LISTEN"]
            ?? arguments.firstIndex(of: "--listen").flatMap({ arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil })
        guard fd != nil || path != nil else { return false }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        // SwiftUI builds its accessibility nodes only for an app an assistive client reads; cmux is that client.
        RemoteLayerAccessibility.enableClientAccessibility(app)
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
        }) { [weak self] in
            guard let self, self.channel != nil else { return }
            self.send(.frame)
        }
        overlays.start()
        if let fd {
            connect(fd: fd, exitWhenClosed: true)
        } else if let path {
            listen(at: path, admits: admits)
        }
        return true
    }

    /// The tab's title the helper set last (nil: none, the tab shows ``name``): each pane that connects gets it, so a
    /// title set before ``run()`` or between panes is not lost.
    public private(set) var title: String?

    /// Sets the tab's title (an empty string goes back to ``name``). Callable any time, before ``run()`` too.
    public func setTitle(_ text: String) {
        title = text
        send(.title(.init(text: text)))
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

    // MARK: Connection

    private func connect(fd: Int32, exitWhenClosed: Bool) {
        let channel = RemoteLayerMainChannel(fd: fd, label: "cmux.remote-layer.helper", onMessage: { [weak self] message in
            self?.handle(message)
        }, onClose: { [weak self] _ in
            self?.disconnected()
            if exitWhenClosed { exit(0) }
        })
        self.channel = channel
        sentContext = 0
        sentPresenting = false
        lastTextState = nil
        pendingGeometry = nil
        motion = RemoteLayerMotionBurst()
        accessibilitySent = nil
        // Fences only from the process on the other end of this socket: cmux. The inbox lets go of those the view cannot
        // draw in time on its own thread, and says so from there: the main thread may be the reason.
        let wire = channel.channel
        fenceInbox = Self.peerPID(of: fd).flatMap {
            RemoteLayerFenceInbox(sender: $0) { fence in wire.send(.fenceReleased(.init(fence: fence))) }
        }
        channel.send(.ready(.init(pid: getpid(), name: name, fenceInbox: fenceInbox?.name)))
        if let title { channel.send(.title(.init(text: title))) }
        onConnection?(true)
    }

    /// The pid of the process on the other end of a Unix socket.
    private static func peerPID(of fd: Int32) -> pid_t? {
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 0 else { return nil }
        return pid
    }

    private func disconnected() {
        channel = nil
        fenceInbox = nil
        pendingGeometry = nil
        motion = RemoteLayerMotionBurst()
        window.hostActive = false
        window.hostFocused = false
        // No pane: nothing of the helper's stays on screen.
        tooltips.dismiss()
        overlays.shown = false
        overlays.stateChanged()
        endLiveResize()
        window.orderOut(nil)
        onConnection?(false)
        listening?.acceptNext()
    }

    private func listen(at path: String, admits: Admission?) {
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard fd >= 0, bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            FileHandle.standardError.write(Data("\(name): cannot listen at \(path)\n".utf8))
            exit(71)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        // Only this user may connect: the socket is the helper's whole surface.
        chmod(path, 0o600)
        guard bound == 0, Darwin.listen(fd, 1) == 0 else {
            FileHandle.standardError.write(Data("\(name): cannot listen at \(path): errno \(errno)\n".utf8))
            exit(71)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let idle: @MainActor () -> Bool = { [weak self] in self.map { $0.channel == nil } ?? false }
        listening = RemoteLayerListener(fd: fd, admits: admits, idle: idle) { [weak self] client in
            guard let self else {
                Darwin.close(client)
                return
            }
            connect(fd: client, exitWhenClosed: false)
        }
    }

    private func send(_ message: RemoteLayerMessage) {
        channel?.send(message)
    }

    // MARK: Messages

    private func handle(_ message: RemoteLayerMessage) {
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
            // Shown until cmux says otherwise (`visibility`; an older cmux never does).
            (overlays.shown, overlays.covered) = (true, false)
            apply(hello.geometry, live: false)
            input.hover.refreshTrackingAreas(all: true)
            apply(hello.appearance)
            window.orderFront(nil)
            window.makeFirstResponder(view.acceptsFirstResponder ? view : window.initialFirstResponder)
            overlays.stateChanged()
            overlaysChanged()
            contentChanged()
        case .appearance(let appearance):
            apply(appearance)
        case .focus(let focus):
            window.hostFocused = focus.focused
            if !focus.focused { paneTurnedAway() }
            overlays.stateChanged()
            refreshKeyState()
            onFocus?(focus.focused)
        case .activation(let activation):
            window.hostActive = activation.active
            if !activation.active { tooltips.dismiss() }
            overlays.stateChanged()
            refreshKeyState()
        case .visibility(let visibility):
            if !visibility.shown || visibility.covered { tooltips.dismiss() }
            (overlays.shown, overlays.covered) = (visibility.shown, visibility.covered)
        case .mouse(let mouse):
            input.mouse(mouse)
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
        case .quit:
            channel?.close()
        default:
            break
        }
    }

    /// What cmux was told last about windows of the helper's over the pane (`presenting`).
    private var sentPresenting = false

    /// A popover, a sheet or an alert opened or closed: the keyboard's window may be another, and cmux hears whether
    /// any is up (it then follows the pane's place each refresh).
    private func overlaysChanged() {
        let presenting = !overlays.windows.isEmpty
        if presenting != sentPresenting {
            sentPresenting = presenting
            send(.presenting(.init(shown: presenting)))
        }
        refreshKeyState()
    }

    /// The pane lost the keyboard, moved or changed size: a tooltip goes, and so does a popover that closes when the
    /// person turns elsewhere, as both do in an app's own window.
    private func paneTurnedAway() {
        tooltips.dismiss()
        overlays.closeTransient()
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

    /// The most a picture may take on the wire: the channel queues at most 4 MiB the peer has not read yet.
    static let maxPictureBytes = 3 * 1024 * 1024

    /// The view drawn by AppKit into a PNG, for cmux's screenshot of its window: at the window's scale, else smaller
    /// until it fits in ``maxPictureBytes``; an empty `png` when nothing fits.
    private func picture(id: UInt64) -> RemoteLayerMessage.Picture {
        let content = stage
        guard content.bounds.width >= 1, content.bounds.height >= 1 else {
            return .init(id: id, png: "", scale: 0)
        }
        let bounds = content.bounds
        let custom = onPicture?()
        let encoded = Self.encodePicture(size: bounds.size, scale: window.backingScaleFactor, maxBytes: Self.maxPictureBytes) { rep in
            if let custom {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                NSGraphicsContext.current?.cgContext.draw(custom, in: CGRect(origin: .zero, size: bounds.size))
                NSGraphicsContext.restoreGraphicsState()
            } else {
                content.cacheDisplay(in: bounds, to: rep)
            }
            self.drawOverlays(into: rep)
        }
        return .init(id: id, png: encoded?.png.base64EncodedString() ?? "", scale: Double(encoded?.scale ?? 0))
    }

    /// Draws what the helper shows over the pane now (a popover, a sheet, an alert, a tooltip) into a picture of the
    /// pane, where each is on screen: cmux's screenshot of its window and `remoteLayer.shot` show what the person sees.
    private func drawOverlays(into rep: NSBitmapImageRep) {
        var shown = overlays.presentable ? overlays.windows : []
        if let tip = tooltipPanel.window { shown.append(tip) }
        guard !shown.isEmpty, let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        let pane = window.convertToScreen(stage.convert(stage.bounds, to: nil))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        for overlay in shown {
            guard let view = overlay.contentView?.superview ?? overlay.contentView,
                  let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: image)
            _ = image.draw(in: NSRect(x: overlay.frame.minX - pane.minX, y: overlay.frame.minY - pane.minY, width: overlay.frame.width,
                                  height: overlay.frame.height))
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// A picture of `size` points as PNG: at `scale` pixels per point, else 1, else 0.5, the first whose base64 fits in
    /// `maxBytes`; `draw` fills a bitmap whose size is in points. Nil when none fits.
    static func encodePicture(size: NSSize, scale: CGFloat, maxBytes: Int, draw: (NSBitmapImageRep) -> Void)
        -> (png: Data, scale: CGFloat)? {
        var scales = [scale, 1, 0.5]
        scales.removeAll { $0 > scale && $0 != 1 }
        for scale in scales {
            let width = Int(size.width * scale), height = Int(size.height * scale)
            guard width > 0, height > 0,
                  let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                             bytesPerRow: 0, bitsPerPixel: 0) else { continue }
            rep.size = size
            draw(rep)
            guard let data = rep.representation(using: .png, properties: [:]), (data.count + 2) / 3 * 4 <= maxBytes else { continue }
            return (data, scale)
        }
        return nil
    }

    private func applyPendingGeometry() {
        guard let geometry = pendingGeometry else { return }
        pendingGeometry = nil
        apply(geometry)
    }

    /// Sizes the view for `geometry` and draws it in one commit, sent at once. With a fence still in time, that commit
    /// carries it: cmux's frame with the pane's new size shows on screen together with this one, never with a picture of
    /// the old size (PROTOCOL.md, "Resizing in step"). Then `resized` tells cmux it is done.
    ///
    /// Only the view's size changes, inside a canvas (the window) that keeps its size and its top left at the pane's:
    /// resizing a window is a round trip to the window server, and cmux places a canvas it already knows, so a view
    /// that has not caught up never moves on screen; the pane beyond it shows ``backgroundColor``.
    /// `live`: a new size of a pane already shown (a resize), not the first one.
    private func apply(_ geometry: RemoteLayerMessage.Geometry, live: Bool = true) {
        let size = NSSize(width: max(geometry.width, 1), height: max(geometry.height, 1))
        let top = NSPoint(x: geometry.screenX, y: geometry.screenY + size.height)
        let canvasSize = canvasSize(for: size, at: top)
        let frame = NSRect(x: top.x, y: top.y - canvasSize.height, width: canvasSize.width, height: canvasSize.height)
        let place = NSRect(x: 0, y: canvasSize.height - size.height, width: size.width, height: size.height)
        let resized = stage.frame.size != size
        let redraw = resized || stage.frame != place || window.frame.size != frame.size
        if live, resized || window.frame.origin != frame.origin { paneTurnedAway() }
        // Only a resize's draws tell the inbox how long a draw takes; the first layout is no measure of them.
        let timed = resized && live
        if timed {
            liveResizeStep()
            fenceInbox?.drawStarted()
        }
        if redraw {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if window.frame != frame { window.setFrame(frame, display: false) }
            stage.frame = place
            if resized { onResize?(size) }
            // Laid out and drawn now, inside this commit: a view drawn on a later turn would show blank or stale in it.
            canvas.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            // Layer-backed views draw when the commit asks them (Core Animation's display pass), which would be after the
            // fence is in the commit, holding cmux's frame through the drawing: they draw here, before it is taken.
            canvas.layer.map(Self.display)
        } else if window.frame != frame {
            // The pane moved, the canvas did not change: nothing to draw.
            window.setFrameOrigin(frame.origin)
        }
        // Taken after drawing, right before the commit: a fence whose deadline passed meanwhile is let go, not carried.
        // Nothing to draw (the pane came back to the size on screen): they are released below without a commit, which
        // shows cmux's frames held on them with the picture already there, of that size.
        var fences = geometry.fence.map { fenceInbox?.take(through: $0) ?? [] } ?? []
        let carried = fences.first?.number
        if redraw {
            if let fence = fences.first, let layer = canvas.layer, let context = RemoteLayerCoreAnimationContext(layer: layer) {
                context.setFencePort(fence.port)
                // The commit holds its own right to the fence until the window server has it: this one can go now, and
                // cmux's frame is held no longer than the commit takes to arrive.
                RemoteLayerFenceInbox.release(fence.port)
                fences.removeFirst()
            }
            CATransaction.commit()
            CATransaction.flush()
        }
        let committed = DispatchTime.now().uptimeNanoseconds
        if timed { fenceInbox?.drawEnded() }
        // After the commit: cmux's frames held on these (older sizes, drawn over by this one) show together with it.
        fences.forEach { RemoteLayerFenceInbox.release($0.port) }
        // The fence this commit carried, not the one asked for: one let go is answered by the inbox (`fenceReleased`).
        // Before the context, so cmux places a new context on the canvas.
        send(.resized(.init(width: size.width, height: size.height, fence: carried, canvasWidth: canvasPlaced ? canvasSize.width : nil,
                            canvasHeight: canvasPlaced ? canvasSize.height : nil, committed: committed)))
        publishContext()
    }

    /// The canvas for a pane of `size` whose top left is at `top`: the size of the screen that point is on (at least
    /// the pane's), kept while the pane stays on that screen and fits, so a live resize never resizes the window. When
    /// that would reach over a screen of another scale (AppKit gives a window the scale of the screen it covers most),
    /// only the part of the pane's screen right of and below the pane, at least the pane.
    private func canvasSize(for size: NSSize, at top: NSPoint) -> NSSize {
        guard canvasPlaced else { return size }
        let screens = NSScreen.screens
        let home = screens.first { $0.frame.minX <= top.x && top.x < $0.frame.maxX && $0.frame.minY < top.y && top.y <= $0.frame.maxY }
        if let canvasFit, canvasFit.screen == home?.frame, canvasFit.size.width >= size.width, canvasFit.size.height >= size.height {
            return canvasFit.size
        }
        // Past the screen's size: in steps of 256 points, so a pane growing beyond it resizes the window rarely.
        func roundUp(_ value: CGFloat) -> CGFloat { (value / 256).rounded(.up) * 256 }
        var fit = NSSize(width: max(home?.frame.width ?? 0, roundUp(size.width)), height: max(home?.frame.height ?? 0, roundUp(size.height)))
        if let home {
            let reach = NSRect(x: top.x, y: top.y - fit.height, width: fit.width, height: fit.height)
            if screens.contains(where: { $0 != home && $0.backingScaleFactor != home.backingScaleFactor && $0.frame.intersects(reach) }) {
                fit = NSSize(width: max(size.width, home.frame.maxX - top.x), height: max(size.height, top.y - home.frame.minY))
            }
        }
        canvasFit = (home?.frame, fit)
        return fit
    }

    /// Draws every layer of a tree that waits to draw.
    private static func display(_ layer: CALayer) {
        layer.displayIfNeeded()
        layer.sublayers?.forEach(display)
    }

    private func paintCanvas() {
        canvas.layer?.backgroundColor = (backgroundColor ?? theme?.background)?.cgColor
    }

    /// A new size: the live resize starts, or goes on for another 0.15 s.
    private func liveResizeStep() {
        resizeQuiet = .now() + .milliseconds(150)
        if !window.liveResizing {
            window.setLiveResize(true)
            onLiveResize?(true)
        }
        liveResizeGeneration += 1
        let generation = liveResizeGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
            // Only the newest size's wait ends it.
            guard let self, self.liveResizeGeneration == generation else { return }
            self.endLiveResize()
        }
    }

    private func endLiveResize() {
        guard window.liveResizing else { return }
        window.setLiveResize(false)
        // Hover areas follow the views' final frames (not each frame of the resize: the pointer is on cmux's edge).
        input.hover.refreshTrackingAreas(all: true)
        onLiveResize?(false)
        contentChanged()
    }

    private func apply(_ appearance: RemoteLayerMessage.Appearance) {
        let named: NSAppearance.Name = appearance.dark ? .darkAqua : .aqua
        NSApp.appearance = NSAppearance(named: named)
        window.appearance = NSAppearance(named: named)
        let theme = Theme(isDark: appearance.dark, background: Self.color(appearance.background) ?? .windowBackgroundColor,
                          foreground: Self.color(appearance.foreground) ?? .labelColor,
                          accentColor: Self.color(appearance.accent) ?? .controlAccentColor)
        if theme != self.theme {
            self.theme = theme
            paintCanvas()
            onTheme?(theme)
        }
    }

    /// AppKit draws focus rings, selections and carets from the key state, which it reads when a view redraws.
    private func refreshKeyState() {
        func redraw(_ view: NSView) {
            view.needsDisplay = true
            view.subviews.forEach(redraw)
        }
        if let content = window.contentView { redraw(content) }
        overlays.windows.compactMap(\.contentView).forEach(redraw)
        contentChanged()
    }

    private func publishContext() {
        let id = window.contextID
        guard id != 0, id != sentContext else { return }
        sentContext = id
        send(.context(.init(id: id)))
    }

    /// After input or a layout pass: a new context id, the text state and the accessibility tree, sent when changed.
    private func contentChanged() {
        guard channel != nil else { return }
        publishContext()
        let state = input.textState()
        if state != lastTextState {
            lastTextState = state
            send(.textState(state))
        }
        guard !accessibilityPending else { return }
        accessibilityPending = true
        // A live resize lays the view out every frame: its tree goes once the resize stops. A view changing on every
        // input (a drag) sends it at most every `RemoteLayerAccessibilityPacing.interval`. The time stays with drawing
        // the frames.
        if let wait = RemoteLayerAccessibilityPacing.wait(now: .now(), resizeQuiet: resizeQuiet, lastSent: accessibilitySent) {
            DispatchQueue.main.asyncAfter(deadline: wait) { [weak self] in
                self?.accessibilityPending = false
                self?.contentChanged()
            }
            return
        }
        // Once per main-actor turn at most: a layout pass can change many views.
        // task-owner: at most one pending (`accessibilityPending`); it only reads the window's views and sends.
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.accessibilityPending = false
            if let tree = self.accessibility.treeIfChanged() {
                self.accessibilitySent = .now()
                self.send(.accessibilityTree(.init(nodes: tree)))
            }
        }
    }

    // MARK: Drag and drop

    private func handleDrag(_ message: RemoteLayerMessage.Drag) {
        let point = window.windowPoint(x: message.x, y: message.y)
        if message.phase == .enter || drag == nil {
            drag = RemoteLayerDragSession(items: message.items, location: point, operations: NSDragOperation(rawValue: message.operations),
                                          window: window)
        }
        guard let session = drag else { return }
        session.draggingLocation = point
        let (operation, accepted) = session.deliver(message.phase, to: session.registeredView(in: window))
        if message.phase == .exit || message.phase == .drop { drag = nil }
        send(.dragReply(.init(seq: message.seq, operation: operation.rawValue, accepted: accepted)))
    }

    private static func color(_ hex: String) -> NSColor? {
        var text = hex.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                       blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
}

/// The helper window's content view: it tells the helper when anything inside laid out, so the text state and the
/// accessibility tree follow the view without polling.
final class RemoteLayerContentView: NSView {
    var onChange: (() -> Void)?

    override func layout() {
        super.layout()
        onChange?()
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        onChange?()
    }
}
