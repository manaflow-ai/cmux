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
/// - cmux started it (`cmux pane open-helper PATH`, a pane restored after a relaunch): the connection is the
///   descriptor `CMUX_REMOTE_LAYER_FD` names.
/// - It started on its own: it listens on the Unix socket `CMUX_REMOTE_LAYER_LISTEN` (or `--listen PATH`) names, and
///   cmux connects to it (`cmux pane attach-helper PATH`). One pane at a time; when the pane closes it waits for the next.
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
    private var channel: RemoteLayerChannel?
    private var drag: RemoteLayerDragSession?
    private var listener: Int32 = -1
    private var listenSource: (any DispatchSourceRead)?
    private var sentContext: UInt32 = 0
    private var lastTextState: RemoteLayerMessage.TextState?
    private var accessibilityPending = false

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
        RemoteLayerCursorCapture.install()
        input.hover.onCursor = { [weak self] in self?.send(.cursor($0)) }
    }

    /// Runs the helper until cmux ends it (a launched helper) or forever (a listening one). Never returns.
    public func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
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

    /// Reports a problem; cmux shows `message` over the pane, and with `fatal` ends the helper.
    public func report(_ message: String, fatal: Bool = false) {
        send(.error(.init(message: message, fatal: fatal)))
    }

    // MARK: Connection

    private func connect(fd: Int32, exitWhenClosed: Bool) {
        let channel = RemoteLayerChannel(fd: fd, queue: .main, label: "cmux.remote-layer.helper", onMessage: { message in
            MainActor.assumeIsolated { [weak self] in self?.handle(message) }
        }, onClose: { _ in
            MainActor.assumeIsolated { [weak self] in
                self?.disconnected()
                if exitWhenClosed { exit(0) }
            }
        })
        self.channel = channel
        sentContext = 0
        lastTextState = nil
        channel.send(.ready(.init(pid: getpid(), name: name)))
        onConnection?(true)
    }

    private func disconnected() {
        channel = nil
        remoteLayerHostState.withLock { $0 = (false, false) }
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
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { [weak self] in self?.acceptNext() } }
        listenSource = source
        source.activate()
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
        switch message {
        case .hello(let hello):
            remoteLayerHostState.withLock { $0 = (hello.active, hello.focused) }
            apply(hello.geometry)
            apply(hello.appearance)
            window.orderFront(nil)
            window.makeFirstResponder(view.acceptsFirstResponder ? view : window.initialFirstResponder)
            contentChanged()
        case .geometry(let geometry):
            apply(geometry)
        case .appearance(let appearance):
            apply(appearance)
        case .focus(let focus):
            remoteLayerHostState.withLock { $0.focused = focus.focused }
            refreshKeyState()
            onFocus?(focus.focused)
        case .activation(let activation):
            remoteLayerHostState.withLock { $0.active = activation.active }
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
            self?.send(.ack(.init(seq: seq)))
            self?.contentChanged()
        }
    }

    private func apply(_ geometry: RemoteLayerMessage.Geometry) {
        let size = NSSize(width: max(geometry.width, 1), height: max(geometry.height, 1))
        // Over the pane's place on its screen, so the window takes that screen's scale; alpha 0 and click-through.
        let frame = NSRect(x: geometry.screenX, y: geometry.screenY, width: size.width, height: size.height)
        if window.frame != frame {
            window.setFrame(frame, display: true)
            onResize?(size)
        }
        publishContext()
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
        // Once per run-loop turn at most: a layout pass can change many views.
        RunLoop.main.perform { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.accessibilityPending = false
                if let tree = self.accessibility.treeIfChanged() { self.send(.accessibilityTree(.init(nodes: tree))) }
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
