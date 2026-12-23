import CmuxNextWakeups
public import CmuxRemoteLayerWire
public import Darwin
import Foundation

@MainActor
protocol RemoteLayerSessionChannel: AnyObject {
    @discardableResult func send(_ message: RemoteLayerMessage) -> Bool
    func close()
    var isClosed: Bool { get }
    var peerPID: pid_t? { get }
}

extension RemoteLayerMainChannel: RemoteLayerSessionChannel {}

/// The process owns the socket, the grant, version negotiation and the restart clock.
/// A tab owns only a registration on it. All mutation is serialized on the main actor.
@MainActor
public final class RemoteLayerHelperRuntime {
    enum Failure: Error { case legacyHelperSupportsOneSurface }

    struct SurfaceRegistration {
        let channel: any RemoteLayerSessionChannel
        let pid: pid_t
        let preview: RemoteLayerHelperSigner?
        let app: String?
        let standing: RemoteLayerHelperStanding
        let facts: RemoteLayerCmuxFacts?
    }

    final class SurfaceChannel: RemoteLayerSessionChannel {
        weak var runtime: RemoteLayerHelperRuntime?
        let id: String
        let args: [String]
        /// The tab the surface is.
        let identity: RemoteLayerTabIdentity?
        /// The helper was sent `surface.open`; what comes for it before waits (RemoteLayerHelperRuntime+Tabs.swift).
        var opened = false
        let tabWait: DemandTimer
        let onMessage: @MainActor (RemoteLayerMessage) -> Void
        let onClose: @MainActor (RemoteLayerChannel.CloseReason) -> Void
        var open: RemoteLayerMessage.SurfaceOpen?
        var state: RemoteLayerMessage.SurfaceState?
        var activation: RemoteLayerMessage.Activation?

        init(_ runtime: RemoteLayerHelperRuntime, id: String, args: [String], identity: RemoteLayerTabIdentity?,
             onMessage: @escaping @MainActor (RemoteLayerMessage) -> Void,
             onClose: @escaping @MainActor (RemoteLayerChannel.CloseReason) -> Void) {
            self.runtime = runtime
            self.id = id
            self.args = args
            self.identity = identity
            tabWait = DemandTimer(owner: "remote-layer.tab", clock: runtime.clock)
            self.onMessage = onMessage
            self.onClose = onClose
        }

        @discardableResult
        func send(_ message: RemoteLayerMessage) -> Bool {
            guard let runtime, runtime.surfaces[id] === self else { return false }
            switch message {
            case .hello(let hello):
                open = .init(id: id, geometry: hello.geometry, appearance: hello.appearance,
                             focus: .init(focused: hello.focused), args: args)
                return runtime.open(self, hello: hello)
            case .quit: close(); return true
            case .surfaceState(let value): state = value
            case .geometry(var geometry):
                geometry.fence = nil
                open?.geometry = geometry
            case .appearance(let look): open?.appearance = look
            case .focus(let focus): open?.focus = focus
            case .activation(let value): activation = value
            default: break
            }
            return runtime.send(id, message)
        }

        func close() {
            guard let runtime, runtime.surfaces[id] === self else { return }
            runtime.remove(id)
            self.runtime = nil
        }

        var isClosed: Bool { runtime?.channel?.isClosed != false }
        var peerPID: pid_t? { runtime?.channel?.peerPID }
    }

    public let source: RemoteLayerHelperSource
    let launcher: any RemoteLayerHelperLaunching
    var channel: RemoteLayerMainChannel?
    var legacyAnswers = RemoteLayerFenceAnswers()
    var handle: RemoteLayerHelperHandle?
    var ending: RemoteLayerHelperEnding?
    var startTask: Task<Void, Error>?
    var surfaces: [String: SurfaceChannel] = [:]
    var pending: [(String, RemoteLayerMessage)] = []
    var ready: RemoteLayerMessage.Ready?
    var firstID: String?
    var sentHello = false
    var earlyTitle: RemoteLayerMessage?
    var generation = 0
    var backoff = Backoff(initial: .seconds(1), maximum: .seconds(30), jitter: 0)
    let retry: DemandTimer
    let stable: DemandTimer
    let connectionTimeout: DemandTimer
    let clock: any Clock<Duration>
    var supervising = false
    var quitting = false
    var exit: RemoteLayerHelperExit?
    var onSurfaceRequest: ((RemoteLayerMessage.SurfaceRequest) -> Void)?
    var onAccessRequest: ((RemoteLayerMessage.AccessRequest) -> Void)?
    var onStanding: ((RemoteLayerHelperStanding, RemoteLayerCmuxFacts?) -> Void)?
    var helperID: String?
    weak var owner: RemoteLayerPanes?
    var isRunning: Bool { channel != nil }
    var initialAppearance: RemoteLayerMessage.Appearance?
    var active = false
    var idle = false

    init(source: RemoteLayerHelperSource, launcher: any RemoteLayerHelperLaunching,
         clock: any Clock<Duration> = ContinuousClock()) {
        self.source = source
        self.launcher = launcher
        self.clock = clock
        retry = DemandTimer(owner: "remote-layer.restart", clock: clock)
        stable = DemandTimer(owner: "remote-layer.stable", clock: clock)
        connectionTimeout = DemandTimer(owner: "remote-layer.connect", clock: clock)
    }

    func registerSurface(id: String, args: [String] = [], identity: RemoteLayerTabIdentity? = nil, once: RemoteLayerHelperSigner? = nil,
                         onMessage: @escaping @MainActor (RemoteLayerMessage) -> Void,
                         onClose: @escaping @MainActor (RemoteLayerChannel.CloseReason) -> Void) async throws -> SurfaceRegistration {
        guard !quitting else { throw CancellationError() }
        try await ensureStarted(once: once)
        guard let handle, !quitting else { throw CancellationError() }
        if ready?.version == 1, !surfaces.isEmpty { throw Failure.legacyHelperSupportsOneSurface }
        let proxy = SurfaceChannel(self, id: id, args: args, identity: identity, onMessage: onMessage, onClose: onClose)
        surfaces[id] = proxy
        return SurfaceRegistration(channel: proxy, pid: handle.pid, preview: handle.preview, app: handle.app,
                                   standing: handle.standing, facts: handle.facts)
    }

    func startInBackground() async throws {
        guard !quitting else { return }
        supervising = true
        do { try await ensureStarted(once: nil) }
        catch { supervising = false; throw error }
        bootstrap()
    }

    var backgroundGreeting: RemoteLayerMessage.Hello {
        let zero = RemoteLayerMessage.Geometry(width: 1, height: 1, screenX: 0, screenY: 0, scale: 1)
        let look = initialAppearance ?? .init(dark: false, background: "#000000", foreground: "#ffffff", accent: "#0a84ff")
        var greeting = RemoteLayerMessage.Hello(version: 1, geometry: zero, appearance: look, focused: false,
                                                active: active, canvas: true, cmux: grant.hello)
        greeting.versions = supportedRemoteLayerProtocolVersions.sorted()
        greeting.links = true
        greeting.tabs = true
        return greeting
    }

    func bootstrap() {
        guard !sentHello, let channel else { return }
        sentHello = channel.send(.hello(backgroundGreeting))
    }

    private var grant: RemoteLayerPaneAccess {
        let access = RemoteLayerPaneAccess()
        if let handle { access.set(handle.standing, facts: handle.facts) }
        return access
    }

    /// Protocol 1 accepts only a version-1 hello. Both peers can speak first.
    private func open(_ surface: SurfaceChannel, hello: RemoteLayerMessage.Hello) -> Bool {
        guard let channel, surface.open != nil else { return false }
        if firstID == nil { firstID = surface.id }
        if !sentHello || ready?.version == 1 {
            var greeting = hello
            greeting.version = ready?.version ?? 1
            greeting.versions = supportedRemoteLayerProtocolVersions.sorted()
            greeting.cmux = grant.hello
            greeting.links = true
            greeting.tabs = true
            sentHello = channel.send(.hello(greeting))
            guard sentHello else { return false }
        }
        if ready?.version == 1, let earlyTitle {
            self.earlyTitle = nil
            surface.onMessage(earlyTitle)
        }
        return openSurface(surface)
    }

    func send(_ id: String, _ message: RemoteLayerMessage) -> Bool {
        guard let channel else { return false }
        guard let ready, !waitsForTab(id) || message.isForProcess else {
            // More for a pane that waits for its tab: the pointer moves over it for up to 5 seconds.
            guard pending.count < (self.ready == nil ? 256 : 4096) else { return false }
            pending.append((id, message))
            return true
        }
        if case .access = message { return channel.send(message) }
        if case .surfaceState = message { return ready.version == 1 || channel.send(message) }
        return channel.send(ready.version == 1 ? message : .surface(id: id, message: message))
    }

    private func remove(_ id: String) {
        let removed = surfaces.removeValue(forKey: id)
        removed?.tabWait.cancel()
        pending.removeAll { $0.0 == id }
        if firstID == id { firstID = surfaces.keys.first }
        if ready?.version == 2, removed?.opened == true {
            channel?.send(.surfaceState(.init(id: id, state: .closed)))
            channel?.send(.surfaceClose(.init(id: id)))
        }
        if surfaces.isEmpty && !supervising && !quitting { stop() }
    }

    func notify(_ lifecycle: RemoteLayerMessage.Lifecycle) {
        switch lifecycle.event {
        case .appearance: initialAppearance = lifecycle.appearance
        case .cmuxActive: active = true
        case .cmuxInactive: active = false
        case .idle: idle = true
        case .resumed: idle = false
        default: break
        }
        if ready?.version == 2 { channel?.send(.lifecycle(lifecycle)) }
    }

    func refreshAccess(answering request: Int? = nil, _ answer: String? = nil) async {
        let run = generation
        if let pid = handle?.pid, pid > 0 {
            let (standing, facts) = await launcher.standing(of: pid)
            guard generation == run, handle?.pid == pid else { return }
            let changed = standing != handle?.standing || facts != handle?.facts
            handle?.standing = standing
            handle?.facts = facts
            if standing.helper != nil { handle?.preview = nil }
            onStanding?(standing, facts)
            if changed {
                channel?.send(.access(grant.message))
                notify(.init(event: .accessChanged, access: grant.message))
            }
        }
        if let request {
            var reply = grant.message
            (reply.request, reply.answer) = (request, answer)
            channel?.send(.access(reply))
        }
    }

    func receive(_ message: RemoteLayerMessage) {
        switch message {
        case .ready(let version):
            guard ready == nil else { return }
            guard supportedRemoteLayerProtocolVersions.contains(version.version) else {
                supervising = false
                for surface in Array(surfaces.values) { surface.onMessage(message) }
                stop()
                return
            }
            ready = version
            connectionTimeout.cancel()
            if version.version == 1 {
                if let earlyTitle, let firstID, let surface = surfaces[firstID] {
                    self.earlyTitle = nil
                    surface.onMessage(earlyTitle)
                }
                let selected = firstID ?? surfaces.keys.first
                firstID = selected
                for surface in Array(surfaces.values) where surface.id != selected {
                    surface.onClose(.protocolError("protocol 1 supports one surface"))
                    remove(surface.id)
                }
            } else {
                if !sentHello { bootstrap() }
                if let initialAppearance { notify(.init(event: .appearance, appearance: initialAppearance)) }
                notify(.init(event: active ? .cmuxActive : .cmuxInactive))
                if idle { notify(.init(event: .idle)) }
            }
            for surface in Array(surfaces.values) {
                surface.onMessage(message)
                surface.opened = false
                if surface.open != nil { _ = openSurface(surface) }
            }
            let queued = pending
            pending.removeAll()
            for (id, value) in queued where surfaces[id] != nil { _ = send(id, value) }
        case .surface(let id, let payload):
            guard ready?.version == 2, let surface = surfaces[id], surface.open != nil else { return }
            switch payload {
            case .ready, .surface, .accessRequest, .surfaceRequest: return
            default: surface.onMessage(payload)
            }
        case .accessRequest(let request): if !quitting { onAccessRequest?(request) }
        case .tabsCheck(let check): answer(check)
        case .surfaceRequest(let request):
            if ready?.version == 2, handle?.preview == nil, !quitting { onSurfaceRequest?(request) }
        case .notify where ready?.version == 2:
            // A process-level notification (the SDK's `helper.notify` with several panes) marks the helper's first
            // open tab; with no tab open there is nothing to mark or show, so it is dropped. Badges are per tab: a v2
            // helper sends them inside `surface.message`, and a bare one has no tab to land on.
            if let firstID, let surface = surfaces[firstID], surface.open != nil { surface.onMessage(message) }
        default:
            if ready?.version == 1, let firstID, let surface = surfaces[firstID] { surface.onMessage(message) }
            else if case .title = message, ready?.version != 2 { earlyTitle = message }
        }
    }
}
