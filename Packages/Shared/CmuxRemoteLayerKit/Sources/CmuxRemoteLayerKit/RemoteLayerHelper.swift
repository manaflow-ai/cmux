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
    /// The pane's size changed, in points (the view is already resized).
    public var onResize: ((NSSize) -> Void)?
    /// A pane connected (true) or closed (false).
    public var onConnection: ((Bool) -> Void)?
    public private(set) var theme: Theme?

    private let window: RemoteLayerWindow
    private let input: RemoteLayerInput
    private let accessibility: RemoteLayerAccessibility
    private var channel: RemoteLayerMainChannel?
    private var drag: RemoteLayerDragSession?
    private var listener: Int32 = -1
    private var listenSource: RemoteLayerMainReadSource?
    private var sentContext: UInt32 = 0
    private var lastTextState: RemoteLayerMessage.TextState?
    private var accessibilityPending = false
    /// Tells the helper when AppKit enters and leaves a tracking loop (``RemoteLayerInput/tracking``).
    private var trackingLoops: RemoteLayerTrackingLoops?
    /// Where cmux sends resize fences for this connection (nil: none, the pane resizes without waiting).
    private var fenceInbox: RemoteLayerFenceInbox?
    /// The newest geometry not applied yet: a burst of them (a live resize) is applied once, at its newest.
    private var pendingGeometry: RemoteLayerMessage.Geometry?
    /// Until when the accessibility tree waits: 0.15 seconds after the last resize.
    private var resizeQuiet: DispatchTime?

    public init(name: String, view: NSView) {
        _ = RemoteLayerApplication.shared
        self.name = name
        self.view = view
        window = RemoteLayerWindow(size: NSSize(width: 400, height: 300))
        input = RemoteLayerInput(window: window)
        accessibility = RemoteLayerAccessibility(window: window)
        let container = RemoteLayerContentView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        container.wantsLayer = true
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
        window.contentView = container
        window.initialFirstResponder = view
        container.onChange = { [weak self] in self?.contentChanged() }
        input.hover.onCursor = { [weak self] in self?.send(.cursor($0)) }
    }

    /// Runs the helper until cmux ends it (a launched helper) or forever (a listening one). Never returns.
    public func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        // Entering and leaving a tracking loop updates the text state, so cmux sends keys raw while a menu is open.
        trackingLoops = RemoteLayerTrackingLoops { [weak self] tracking in
            guard let self else { return }
            input.tracking = tracking
            contentChanged()
        }
        let environment = ProcessInfo.processInfo.environment
        let arguments = CommandLine.arguments
        if let fdText = environment["CMUX_REMOTE_LAYER_FD"], let fd = Int32(fdText) {
            connect(fd: fd, exitWhenClosed: true)
        } else if let path = environment["CMUX_REMOTE_LAYER_LISTEN"]
            ?? arguments.firstIndex(of: "--listen").flatMap({ arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }) {
            listen(at: path)
        } else {
            FileHandle.standardError.write(Data("\(name): start me from cmux (CMUX_REMOTE_LAYER_FD), or pass --listen PATH\n".utf8))
            exit(64)
        }
        app.run()
        exit(0)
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
        let channel = RemoteLayerMainChannel(fd: fd, label: "cmux.remote-layer.helper", onMessage: { [weak self] message in
            self?.handle(message)
        }, onClose: { [weak self] _ in
            self?.disconnected()
            if exitWhenClosed { exit(0) }
        })
        self.channel = channel
        sentContext = 0
        lastTextState = nil
        pendingGeometry = nil
        // Fences only from the process on the other end of this socket: cmux.
        fenceInbox = Self.peerPID(of: fd).flatMap { RemoteLayerFenceInbox(sender: $0) }
        channel.send(.ready(.init(pid: getpid(), name: name, fenceService: fenceInbox?.name)))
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
        window.hostActive = false
        window.hostFocused = false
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
        switch message {
        case .hello(let hello):
            window.hostActive = hello.active
            window.hostFocused = hello.focused
            apply(hello.geometry)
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
        guard let content = window.contentView, content.bounds.width >= 1, content.bounds.height >= 1 else {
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

    private func applyPendingGeometry() {
        guard let geometry = pendingGeometry else { return }
        pendingGeometry = nil
        apply(geometry)
    }

    /// Sizes and places the window for `geometry` and draws the view at the new size in one commit, sent at once. With
    /// a fence, that commit carries it: cmux's frame with the pane's new size shows on screen together with this one,
    /// never with a picture of the old size (PROTOCOL.md, "Resizing in step"). Then `resized` tells cmux it is done.
    private func apply(_ geometry: RemoteLayerMessage.Geometry) {
        let size = NSSize(width: max(geometry.width, 1), height: max(geometry.height, 1))
        // Over the pane's place on its screen, so the window takes that screen's scale; alpha 0 and click-through.
        let frame = NSRect(x: geometry.screenX, y: geometry.screenY, width: size.width, height: size.height)
        let fences = geometry.fence.map { fenceInbox?.take(through: $0) ?? [] } ?? []
        let resized = window.frame.size != size
        if resized { resizeQuiet = .now() + .milliseconds(150) }
        // Nothing to draw (the pane came back to the size on screen): the fences are released below without a commit,
        // which shows cmux's frames held on them with the picture already there, of that size.
        if window.frame != frame {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let fence = fences.first, let layer = window.contentView?.layer,
               let context = RemoteLayerCoreAnimationContext(layer: layer) {
                context.setFencePort(fence.port)
            }
            window.setFrame(frame, display: false)
            if resized {
                input.hover.refreshTrackingAreas(all: true)
                onResize?(size)
            }
            // Laid out and drawn now, inside this commit: a view drawn on a later turn would show blank or stale in it.
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.commit()
            CATransaction.flush()
        }
        // After the commit: cmux's frames held on these show together with it.
        fences.forEach { RemoteLayerFenceInbox.release($0.port) }
        publishContext()
        // The fence this commit carried, not the one asked for: one that never came is not answered, so cmux stops
        // holding its frame for it at its deadline.
        send(.resized(.init(width: size.width, height: size.height, fence: fences.first?.number)))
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
        publishContext()
        let state = input.textState()
        if state != lastTextState {
            lastTextState = state
            send(.textState(state))
        }
        guard !accessibilityPending else { return }
        accessibilityPending = true
        if let quiet = resizeQuiet, quiet > .now() {
            // A live resize lays the view out every frame; its tree goes once the resize stops, and the time stays
            // with drawing the frames.
            DispatchQueue.main.asyncAfter(deadline: quiet) { [weak self] in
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
            if let tree = self.accessibility.treeIfChanged() { self.send(.accessibilityTree(.init(nodes: tree))) }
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
