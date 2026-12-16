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
    private var channel: RemoteLayerMainChannel?
    private var drag: RemoteLayerDragSession?
    private var listener: Int32 = -1
    private var listenSource: RemoteLayerMainReadSource?
    private var sentContext: UInt32 = 0
    private var lastTextState: RemoteLayerMessage.TextState?
    private var accessibilityPending = false
    /// A size is being drawn (``apply(_:live:)``): what changed with it is sent after its commit.
    private var drawing = false
    /// The content changed while a size was drawn (its layout pass): looked at once the commit is out.
    private var changedWhileDrawing = false
    /// Tells the helper when AppKit enters and leaves a tracking loop (``RemoteLayerInput/tracking``).
    private var trackingLoops: RemoteLayerTrackingLoops?
    /// Tells cmux after each commit, so its window shows the helper's new picture (``RemoteLayerFrameSignal``).
    private var frameSignal: RemoteLayerFrameSignal?
    /// Where cmux sends resize fences for this connection (nil: none, the pane resizes without waiting).
    private var fenceInbox: RemoteLayerFenceInbox?
    /// The newest geometry not applied yet: a burst of them (a live resize) is applied once, at its newest.
    private var pendingGeometry: RemoteLayerMessage.Geometry?
    /// The geometries read and not handled yet: one with none read after it is drawn at once.
    let arrivals = RemoteLayerGeometryArrivals()
    /// DEV: each size's timings, when the environment asks (``RemoteLayerResizeTimings``).
    private let timings = RemoteLayerResizeTimings.fromEnvironment()
    /// DEV: the earlier resize path, to compare (``RemoteLayerResizeTuning``).
    private let tuning = RemoteLayerResizeTuning.fromEnvironment()
    /// DEV: the timings of ``pendingGeometry`` so far.
    private var pendingTiming: RemoteLayerResizeTimings.Sample?
    /// DEV: the inbox's fences let go as of the last size measured.
    private var releasedBefore = 0
    /// Held while a pane is connected (``RemoteLayerHelper/connect(fd:exitWhenClosed:)``).
    private var activity: (any NSObjectProtocol)?
    /// The helper runs as an app on screen does: a pane is connected (tests).
    var holdsActivity: Bool { activity != nil }
    /// Until when the accessibility tree waits: 0.15 seconds after the last resize.
    private var resizeQuiet: DispatchTime?
    /// Pointer motion not replayed yet (``RemoteLayerMotionBurst``).
    private var motion = RemoteLayerMotionBurst()
    /// When the accessibility tree was last sent (``RemoteLayerAccessibilityPacing``).
    private var accessibilitySent: DispatchTime?

    public init(name: String, view: NSView) {
        _ = RemoteLayerApplication.shared
        // Before the view's scroll views pick how they scroll.
        RemoteLayerScrolling.useMainThreadScrolling()
        self.name = name
        self.view = view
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
        canvas.addSubview(stage)
        window.contentView = canvas
        window.initialFirstResponder = view
        stage.onChange = { [weak self] in self?.contentChanged() }
        input.hover.onCursor = { [weak self] in self?.send(.cursor($0)) }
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
    @discardableResult
    public func start(listen listenPath: String? = nil) -> Bool {
        let environment = ProcessInfo.processInfo.environment
        let arguments = CommandLine.arguments
        let fd = listenPath == nil ? environment["CMUX_REMOTE_LAYER_FD"].flatMap { Int32($0) } : nil
        let path = listenPath ?? environment["CMUX_REMOTE_LAYER_LISTEN"]
            ?? arguments.firstIndex(of: "--listen").flatMap({ arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil })
        guard fd != nil || path != nil else { return false }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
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
        if let fd {
            connect(fd: fd, exitWhenClosed: true)
        } else if let path {
            listen(at: path)
        }
        return true
    }

    /// Sets the tab's title.
    public func setTitle(_ text: String) {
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
        arrivals.reset()
        // Each geometry is counted as it is read, off the main thread: the main thread draws one at once when no newer
        // one is on its way.
        let arrivals = arrivals
        // User-interactive: cmux's new sizes are read here, each with a frame's deadline.
        let channel = RemoteLayerMainChannel(fd: fd, label: "cmux.remote-layer.helper", qos: tuning.defaultQoS ? .unspecified : .userInteractive,
                                             peek: { message in
            if case .geometry = message { arrivals.arrived() }
        }, onMessage: { [weak self] message in
            self?.handle(message)
        }, onClose: { [weak self] _ in
            self?.disconnected()
            if exitWhenClosed { exit(0) }
        })
        self.channel = channel
        sentContext = 0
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
        // The helper's window is never seen (its alpha is 0), so macOS takes the app for a hidden one and may nap it:
        // its threads then run at a background priority, on the efficiency cores, and its timers are put off. Its
        // picture is on screen, in cmux's pane, and is drawn in step with cmux's frames: while a pane is connected it
        // runs as an app on screen does. Idle, it still sleeps (nothing wakes its run loop), and the Mac may still sleep.
        if activity == nil, !tuning.noActivity {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep],
                                                             reason: "\(name) draws a pane cmux shows")
        }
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
        pendingTiming = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        timings?.flush()
        motion = RemoteLayerMotionBurst()
        window.hostActive = false
        window.hostFocused = false
        endLiveResize()
        window.orderOut(nil)
        onConnection?(false)
        acceptNext()
    }

    private func listen(at path: String) {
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
        listener = fd
        listenSource = RemoteLayerMainReadSource(fd: fd) { [weak self] in self?.acceptNext() }
    }

    private func acceptNext() {
        guard listener >= 0, channel == nil else { return }
        let client = accept(listener, nil, nil)
        guard client >= 0 else { return }
        // Only a peer of this user: cmux runs as the person, as the helper does.
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
            Darwin.close(client)
            return
        }
        connect(fd: client, exitWhenClosed: false)
    }

    private func send(_ message: RemoteLayerMessage) {
        channel?.send(message)
    }

    // MARK: Messages

    private func handle(_ message: RemoteLayerMessage) {
        if case .geometry(var geometry) = message {
            // A live resize sends a geometry per frame, and a helper that falls behind draws only the newest one. It
            // carries the burst's newest fence, so the one commit that draws it shows cmux's frames held on every fence
            // of the burst. The newest one read is drawn now, in the turn that delivered it: a turn later it would wait
            // behind everything else queued on the main thread (Swift's main-actor jobs too), and a run-loop pass,
            // with its deadline running. An older one waits for the newer ones behind it, in this read or the next.
            let (read, newer) = arrivals.handled()
            if timings != nil { noteArrival(read: read) }
            if pendingGeometry == nil {
                DispatchQueue.main.async { [weak self] in self?.applyPendingGeometry(hops: 1) }
            }
            if geometry.fence == nil { geometry.fence = pendingGeometry?.fence }
            pendingGeometry = geometry
            if !newer, !tuning.twoHops { applyPendingGeometry(hops: 0) }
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
        }
        return .init(id: id, png: encoded?.png.base64EncodedString() ?? "", scale: Double(encoded?.scale ?? 0))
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

    private func applyPendingGeometry(hops: Int = 0) {
        guard let geometry = pendingGeometry else { return }
        pendingGeometry = nil
        pendingTiming?.hops = hops
        apply(geometry)
    }

    /// DEV: a geometry read at `read` was handled now (``RemoteLayerResizeTimings``).
    private func noteArrival(read: UInt64?) {
        let now = DispatchTime.now().uptimeNanoseconds
        var sample = RemoteLayerResizeTimings.Sample()
        sample.merged = pendingTiming.map { $0.merged + 1 } ?? 0
        sample.read = read ?? now
        sample.handled = now
        let screen = window.screen ?? NSScreen.main
        sample.vsyncDeadline = RemoteLayerResizeTimings.vsyncDeadline(now: sample.read, last: screen?.lastDisplayUpdateTimestamp ?? 0,
                                                                      period: screen?.displayUpdateGranularity ?? 0)
        pendingTiming = sample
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
        // Only a resize's draws tell the inbox how long a draw takes; the first layout is no measure of them.
        let timed = resized && live
        var sample = timings == nil || !live ? nil : pendingTiming
        pendingTiming = nil
        func stamp(_ field: WritableKeyPath<RemoteLayerResizeTimings.Sample, UInt64>) {
            sample?[keyPath: field] = DispatchTime.now().uptimeNanoseconds
        }
        stamp(\.start)
        if timed {
            liveResizeStep()
            fenceInbox?.drawStarted()
        }
        // Only the drawing between the size and its commit: the layout pass's text state, context and accessibility tree
        // are for after it.
        drawing = !tuning.contentInDraw
        if redraw {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if window.frame != frame { window.setFrame(frame, display: false) }
            stage.frame = place
            if resized { onResize?(size) }
            // Laid out and drawn now, inside this commit: a view drawn on a later turn would show blank or stale in it.
            canvas.layoutSubtreeIfNeeded()
            stamp(\.laidOut)
            window.displayIfNeeded()
            stamp(\.displayed)
            // Layer-backed views draw when the commit asks them (Core Animation's display pass), which would be after the
            // fence is in the commit, holding cmux's frame through the drawing: they draw here, before it is taken.
            canvas.layer.map(Self.display)
            stamp(\.walked)
        } else if window.frame != frame {
            // The pane moved, the canvas did not change: nothing to draw.
            window.setFrameOrigin(frame.origin)
        }
        // Taken after drawing, right before the commit: a fence whose deadline passed meanwhile is let go, not carried.
        // Nothing to draw (the pane came back to the size on screen): they are released below without a commit, which
        // shows cmux's frames held on them with the picture already there, of that size.
        var fences = geometry.fence.map { fenceInbox?.take(through: $0) ?? [] } ?? []
        let carried = fences.first?.number
        stamp(\.taken)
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
        if var measured = sample, resized, let timings {
            measured.width = size.width
            measured.height = size.height
            measured.committed = committed
            measured.fence = geometry.fence
            measured.carried = carried
            measured.fenceDeadline = (carried ?? geometry.fence).flatMap { fenceInbox?.deadline(of: $0) } ?? 0
            let released = fenceInbox?.released ?? 0
            measured.released = released - min(releasedBefore, released)
            releasedBefore = released
            measured.live = window.liveResizing
            timings.record(measured)
        }
        // After the commit: cmux's frames held on these (older sizes, drawn over by this one) show together with it.
        fences.forEach { RemoteLayerFenceInbox.release($0.port) }
        // The fence this commit carried, not the one asked for: one let go is answered by the inbox (`fenceReleased`).
        // Before the context, so cmux places a new context on the canvas.
        send(.resized(.init(width: size.width, height: size.height, fence: carried, canvasWidth: canvasPlaced ? canvasSize.width : nil,
                            canvasHeight: canvasPlaced ? canvasSize.height : nil, committed: committed)))
        drawing = false
        if changedWhileDrawing {
            changedWhileDrawing = false
            contentChanged()
        } else {
            publishContext()
        }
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
        timings?.flush()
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
        // A layout pass inside a size's draw: the caret's place (which can lay text out) waits for the commit, which
        // has a deadline.
        if drawing {
            changedWhileDrawing = true
            return
        }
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
        let view = session.registeredView(in: window)
        var operation: NSDragOperation = []
        var accepted = false
        if session.destination !== view {
            session.destination?.draggingExited(session)
            session.destination = view
            if let view { operation = view.draggingEntered(session) }
        } else if let view {
            operation = view.draggingUpdated(session)
        }
        switch message.phase {
        case .exit:
            view?.draggingExited(session)
            drag = nil
        case .drop:
            if let view, view.prepareForDragOperation(session) {
                accepted = view.performDragOperation(session)
                view.concludeDragOperation(session)
            }
            drag = nil
        case .enter, .update:
            break
        }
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
