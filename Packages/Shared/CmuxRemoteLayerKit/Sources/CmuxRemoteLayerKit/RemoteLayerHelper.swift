public import AppKit
public import CmuxRemoteLayerWire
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
///   cmux connects to it (`remoteLayer.open {socket}`). It accepts one host connection at a time.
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
    /// The single-view initializer stays on v1. A factory opts in to v2 and is
    /// called once per surface, never for a process-only hello.
    public typealias Factory = @MainActor (RemoteLayerMessage.SurfaceOpen, RemoteLayerCmux) -> RemoteLayerSurface
    private let makeSurface: Factory?
    private lazy var legacy = RemoteLayerSurface(view: view)
    private(set) var surfaces: [String: RemoteLayerSurface] = [:]
    private var channel: RemoteLayerMainChannel?
    private var listening: RemoteLayerListener?
    /// cmux's app-level state. It is the same whether or not a surface is open,
    /// so a helper with no pane reads it exactly as one with panes does.
    public private(set) var isActive = false
    public private(set) var isIdle = false
    private var quitting = false
    public let cmux = RemoteLayerCmux()
    /// What cmux keeps for the helper and all its tabs share: preferences, recent files. A tab's own is
    /// ``RemoteLayerSurface/storage``.
    public let storage = RemoteLayerStorage(scope: .shared)
    /// The one pane of a helper made with ``init(name:view:)``, for its ``RemoteLayerSurface/storage`` and
    /// ``RemoteLayerSurface/link`` (set once cmux connects); nil for a helper that makes a surface per tab.
    public var pane: RemoteLayerSurface? { makeSurface == nil ? legacy : nil }
    public var onConnection: ((Bool) -> Void)?
    public var onSurfaceOpen: ((RemoteLayerMessage.SurfaceOpen) -> Void)?
    public var onSurfaceState: ((RemoteLayerMessage.SurfaceState) -> Void)?
    public var onSurfaceClosed: ((RemoteLayerMessage.SurfaceClose) -> Void)?
    public var onIdle: ((Bool) -> Void)?
    public var onWillQuit: (() -> Void)?
    public var onActive: ((Bool) -> Void)?
    /// Every app lifecycle message, unknown events included, after `isActive`, `isIdle`, the theme and access took it in
    /// (and before `onWillQuit` for `willQuit`): one place to log or trace all of them.
    public var onLifecycle: ((RemoteLayerMessage.Lifecycle) -> Void)?
    public var onTheme: ((Theme) -> Void)? { didSet { if makeSurface == nil { legacy.onTheme = onTheme } } }
    public private(set) var theme: Theme?
    public var onFocus: ((Bool) -> Void)? { didSet { legacy.onFocus = onFocus } }
    public var onResize: ((NSSize) -> Void)? { didSet { legacy.onResize = onResize } }
    public var onLiveResize: ((Bool) -> Void)? { didSet { legacy.onLiveResize = onLiveResize } }
    public var onPicture: (() -> CGImage?)? { didSet { legacy.onPicture = onPicture } }
    public var backgroundColor: NSColor? { didSet { legacy.backgroundColor = backgroundColor } }
    public private(set) var title: String?
    /// Whether the connected cmux opens this app's web links (`hello.links`): false with an older cmux and while
    /// disconnected, when ``open(_:background:)`` opens them itself (RemoteLayerHelper+Links.swift).
    var cmuxOpensLinks = false
    /// Opens a link outside cmux: the default browser, or the app for the URL's scheme. Tests replace it.
    var openOutside: @MainActor (URL) -> Void = { _ = NSWorkspace.shared.open($0) }

    public convenience init(name: String, view: NSView) {
        self.init(name: name, view: view, makeSurface: nil)
        legacy.linkHelper = self
    }

    /// A helper whose one pane is `pane`, made with its own view.
    convenience init(name: String, pane: RemoteLayerSurface) {
        self.init(name: name, view: pane.view, makeSurface: nil)
        legacy = pane
        pane.linkHelper = self
        pane.shared.storage = storage
    }

    public convenience init(name: String, makeSurface: @escaping Factory) {
        self.init(name: name, view: NSView(), makeSurface: makeSurface)
    }

    private init(name: String, view: NSView, makeSurface: Factory?) {
        self.makeSurface = makeSurface
        if !RemoteLayerApplication.adopt(RemoteLayerApplication.shared) {
            FileHandle.standardError.write(Data("\(name): the app's own NSApplication subclass is kept; it draws as an inactive app in cmux\n".utf8))
        }
        // Before the view's scroll views pick how they scroll.
        RemoteLayerScrolling.useMainThreadScrolling()
        self.name = name
        self.view = view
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
        if let fd {
            connect(fd: fd, exitWhenClosed: true)
        } else if let path {
            listen(at: path, admits: admits)
        }
        return true
    }

    public func setTitle(_ text: String) {
        title = text
        if makeSurface == nil { legacy.setTitle(text) }
        for surface in surfaces.values { surface.setTitle(text) }
    }

    /// The count the helper set last with ``setBadge(_:)`` (0: none). A single-view (v1) helper shows it on its tab; a
    /// factory (v2) helper shows it on every open pane's tab and on each pane opened later. For one pane's own count,
    /// use ``RemoteLayerSurface/setBadge(_:)``. cmux adds the counts of a helper's tabs for its Settings row.
    public private(set) var badge = 0

    /// Shows `count` on the helper's tab (v2: every pane's tab) and on its row in Settings > Helper Apps; 0 or less
    /// clears it. Callable any time, before ``run()`` too.
    public func setBadge(_ count: Int) {
        badge = max(count, 0)
        if makeSurface == nil { legacy.setBadge(badge) }
        for surface in surfaces.values { surface.setBadge(badge) }
    }

    /// Clears the badge: ``setBadge(_:)`` with 0.
    public func clearBadge() {
        setBadge(0)
    }

    /// Posts a notification through cmux, as `cmux notify` does: it marks the helper's tab unread (v2: its first open
    /// pane's tab; ``RemoteLayerSurface/notify(title:body:)`` picks one), shows in cmux's notifications and, as the
    /// person's notification settings say, as a banner. cmux posts it only for a build the person uses (not one in
    /// Preview).
    ///
    /// - Returns: false when no pane is connected: nothing was sent, and nothing is kept for a later pane (a
    ///   notification is about now).
    @discardableResult
    public func notify(title: String, body: String = "") -> Bool {
        if makeSurface == nil { return legacy.notify(title: title, body: body) }
        guard let channel, !surfaces.isEmpty else { return false }
        return channel.send(.notify(.init(title: title, body: body)))
    }

    public func contentDidChange() {
        if makeSurface == nil { legacy.contentDidChange() }
        for surface in surfaces.values { surface.contentDidChange() }
    }

    public func report(_ message: String, fatal: Bool = false) {
        if makeSurface == nil { legacy.report(message, fatal: fatal) }
        for surface in surfaces.values { surface.report(message, fatal: fatal) }
    }

    public func requestSurface(args: [String] = [], title: String? = nil) {
        channel?.send(.surfaceRequest(.init(args: args, title: title)))
    }

    static func encodePicture(size: NSSize, scale: CGFloat, maxBytes: Int, draw: (NSBitmapImageRep) -> Void)
        -> (png: Data, scale: CGFloat)? {
        RemoteLayerSurface.encodePicture(size: size, scale: scale, maxBytes: maxBytes, draw: draw)
    }

    func connect(fd: Int32, exitWhenClosed: Bool) {
        let channel = RemoteLayerMainChannel(fd: fd, label: "cmux.remote-layer.helper", onMessage: { [weak self] message in
            self?.handle(message)
        }, onClose: { [weak self] _ in
            self?.disconnected()
            if exitWhenClosed { exit(0) }
        })
        self.channel = channel
        quitting = false
        cmux.connected { [weak channel] in channel?.send($0) }
        storage.connect { [weak channel] in channel?.send($0) }
        if makeSurface == nil {
            let wire = channel.channel
            legacy.fenceInbox = Self.peerPID(of: fd).flatMap {
                RemoteLayerFenceInbox(sender: $0) { fence in wire.send(.fenceReleased(.init(fence: fence))) }
            }
            channel.send(.ready(.init(version: 1, pid: getpid(), name: name, fenceInbox: legacy.fenceInbox?.name, storage: true)))
            legacy.bind { [weak channel] in channel?.send($0) }
        } else {
            channel.send(.ready(.init(version: 2, pid: getpid(), name: name, storage: true)))
        }
        if makeSurface == nil { onConnection?(true) }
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
        cmuxOpensLinks = false
        isActive = false
        isIdle = false
        cmux.disconnected()
        storage.disconnect()
        if makeSurface == nil { legacy.close() }
        for surface in surfaces.values { surface.close() }
        surfaces.removeAll()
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

    private func handle(_ message: RemoteLayerMessage) {
        switch message {
        case .hello(let hello):
            cmux.apply(hello.cmux)
            cmuxOpensLinks = hello.links == true
            isActive = hello.active
            if makeSurface == nil { NSApp.appearance = NSAppearance(named: hello.appearance.dark ? .darkAqua : .aqua) }
            if makeSurface == nil { legacy.handle(message); theme = legacy.theme }
            else {
                apply(hello.appearance)
                onConnection?(true)
            }
        case .access(let access): cmux.apply(access)
        case .surfaceOpen(let open):
            guard let makeSurface, surfaces[open.id] == nil else { return }
            if !storage.isLoaded { storage.load(nil) }  // an older cmux: it said nothing before its first pane
            let surface = makeSurface(open, cmux)
            surface.opened(open, shared: storage)
            surfaces[open.id] = surface
            surface.linkHelper = self
            if let title, surface.title == nil { surface.setTitle(title) }
            if badge > 0, surface.badge == 0 { surface.setBadge(badge) }
            surface.bind { [weak channel, id = open.id] in channel?.send(.surface(id: id, message: $0)) }
            surface.handle(.hello(.init(geometry: open.geometry, appearance: open.appearance,
                                        focused: open.focus.focused, active: isActive, canvas: true)))
            onSurfaceOpen?(open)
        case .surface(let id, let nested): surfaces[id]?.handle(nested)
        case .storage(let opened):
            if opened.scope == .shared { storage.load(opened.contents) }
            else if makeSurface == nil { legacy.load(opened) }
        case .surfaceState(let state):
            guard let surface = surfaces[state.id] else { return }
            surface.pause(state.state != .visible && state.state != .focused)
            onSurfaceState?(state)
            if state.state == .closed { close(.init(id: state.id)) }
        case .surfaceClose(let request): close(request)
        case .lifecycle(let lifecycle):
            // willQuit is reported before the helper's own flush; every other event once its state is applied.
            if lifecycle.event == .willQuit { onLifecycle?(lifecycle) }
            switch lifecycle.event {
            case .idle, .resumed:
                isIdle = lifecycle.event == .idle
                onIdle?(isIdle)
            case .willQuit: willQuit()
            case .appearance: if let appearance = lifecycle.appearance { apply(appearance) }
            case .cmuxActive, .cmuxInactive:
                isActive = lifecycle.event == .cmuxActive
                onActive?(isActive)
            case .accessChanged: if let access = lifecycle.access { cmux.apply(access) }
            case .unknown: break
            }
            if lifecycle.event != .willQuit { onLifecycle?(lifecycle) }
        case .quit:
            willQuit()
            // Also what was written since willQuit.
            storage.finish()
            if makeSurface == nil { legacy.storage.finish() }
            for surface in surfaces.values { surface.storage.finish() }
            channel?.closeWhenSent()
        default:
            if storage.handle(message) { return }
            if makeSurface == nil {
                if case .appearance(let look) = message { NSApp.appearance = NSAppearance(named: look.dark ? .darkAqua : .aqua) }
                legacy.handle(message)
                theme = legacy.theme
            }
        }
    }

    /// The pane a link the app opens belongs to: a one-view helper's pane, else the focused surface, else any open one.
    var linkSurface: RemoteLayerSurface? {
        if makeSurface == nil { return legacy }
        return surfaces.values.first { $0.window.hostFocused } ?? surfaces.values.first
    }

    private func close(_ request: RemoteLayerMessage.SurfaceClose) {
        guard let surface = surfaces.removeValue(forKey: request.id) else { return }
        onSurfaceClosed?(request)  // it can still save
        surface.close()
    }

    private func willQuit() {
        guard !quitting else { return }
        quitting = true
        onWillQuit?()
        saveAll()
    }

    private func saveAll() {
        storage.flush()
        if makeSurface == nil { legacy.storage.flush() }
        for surface in surfaces.values { surface.storage.flush() }
    }

    private func apply(_ appearance: RemoteLayerMessage.Appearance) {
        NSApp.appearance = NSAppearance(named: appearance.dark ? .darkAqua : .aqua)
        let look = Theme(isDark: appearance.dark, background: RemoteLayerSurface.color(appearance.background) ?? .windowBackgroundColor,
                         foreground: RemoteLayerSurface.color(appearance.foreground) ?? .labelColor,
                         accentColor: RemoteLayerSurface.color(appearance.accent) ?? .controlAccentColor)
        if look != theme { theme = look; onTheme?(look) }
    }
}
