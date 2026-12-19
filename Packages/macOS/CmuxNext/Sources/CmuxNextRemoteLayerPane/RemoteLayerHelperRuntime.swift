import CmuxNextWakeups
public import CmuxRemoteLayerWire
public import Darwin
import Foundation

/// The transport used by a pane session. A v1 session gets a real channel. A
/// v2 session gets a surface proxy backed by one shared helper channel.
@MainActor
public protocol RemoteLayerSessionChannel: AnyObject {
    @discardableResult func send(_ message: RemoteLayerMessage) -> Bool
    func close()
    var isClosed: Bool { get }
    var peerPID: pid_t? { get }
}

extension RemoteLayerMainChannel: RemoteLayerSessionChannel {}

/// Owns a helper process and multiplexes its panes as protocol surfaces. The
/// runtime is intentionally independent of a pane view so a helper can stay
/// alive while it has no surfaces and can be supervised after a crash.
@MainActor
public final class RemoteLayerHelperRuntime {
    public enum Failure: Error, Equatable {
        case legacyHelperSupportsOneSurface
    }

    public struct SurfaceRegistration {
        public let channel: any RemoteLayerSessionChannel
        public let pid: pid_t
        public let preview: RemoteLayerHelperSigner?
        public let app: String?
        public let standing: RemoteLayerHelperStanding
        public let facts: RemoteLayerCmuxFacts?
    }

    private struct Endpoint {
        let onMessage: @MainActor (RemoteLayerMessage) -> Void
        let onClose: @MainActor (RemoteLayerChannel.CloseReason) -> Void
    }

    @MainActor
    private final class SurfaceChannel: RemoteLayerSessionChannel {
        let runtime: RemoteLayerHelperRuntime
        let id: RemoteLayerSurfaceID
        let args: [String]
        private(set) var closed = false

        init(runtime: RemoteLayerHelperRuntime, id: RemoteLayerSurfaceID, args: [String]) {
            self.runtime = runtime
            self.id = id
            self.args = args
        }

        @discardableResult
        func send(_ message: RemoteLayerMessage) -> Bool {
            guard !closed else { return false }
            if case .hello(let hello) = message {
                return runtime.openSurface(id: id, args: args, hello: hello)
            }
            if case .quit = message {
                close()
                return true
            }
            if case .surfaceState(let state) = message {
                let addressed = state.id == id ? state : .init(id: id, state: state.state, reason: state.reason)
                return runtime.sendAddressed(id: id, message: .surfaceState(addressed))
            }
            return runtime.sendAddressed(id: id, message: message)
        }

        func close() {
            guard !closed else { return }
            closed = true
            runtime.closeSurface(id: id)
        }

        var isClosed: Bool { closed || runtime.channel?.isClosed != false }
        var peerPID: pid_t? { runtime.channel?.peerPID }
    }

    public let source: RemoteLayerHelperSource
    private let launcher: any RemoteLayerHelperLaunching
    private var once: RemoteLayerHelperSigner?
    private var channel: RemoteLayerMainChannel?
    private var handle: RemoteLayerHelperHandle?
    private var lastStanding = RemoteLayerHelperStanding()
    private var lastFacts: RemoteLayerCmuxFacts?
    private var startTask: Task<RemoteLayerHelperHandle, Error>?
    private var surfaces: [RemoteLayerSurfaceID: Endpoint] = [:]
    private var proxies: [RemoteLayerSurfaceID: SurfaceChannel] = [:]
    private var opened: Set<RemoteLayerSurfaceID> = []
    private var opens: [RemoteLayerSurfaceID: RemoteLayerMessage.SurfaceOpen] = [:]
    private var surfaceOpenSent: Set<RemoteLayerSurfaceID> = []
    private var pendingMessages: [(RemoteLayerSurfaceID, RemoteLayerMessage)] = []
    private var protocolVersion: Int?
    private var processHelloSent = false
    private var generation = 0
    private var restartBackoff = Backoff(initial: .seconds(1), maximum: .seconds(30), jitter: 0)
    private var stopped = false
    private var background = false

    /// Called when the helper asks cmux to create a pane. The owner supplies
    /// the new pane's key and calls `openSurface` for it.
    public var onSurfaceRequest: ((RemoteLayerMessage.SurfaceRequest) -> Void)?
    /// Called for app lifecycle messages before they are fanned out to panes.
    public var onLifecycle: ((RemoteLayerMessage.Lifecycle) -> Void)?

    public var helperID: String? { lastStanding.id }
    public var isRunning: Bool { channel != nil }

    public init(source: RemoteLayerHelperSource, launcher: any RemoteLayerHelperLaunching,
                once: RemoteLayerHelperSigner? = nil) {
        self.source = source
        self.launcher = launcher
        self.once = once
    }

    /// Registers a surface. Starting is shared and serialized, so concurrent
    /// panes never spawn two processes for the same helper route.
    public func registerSurface(id: RemoteLayerSurfaceID, args: [String] = [], once: RemoteLayerHelperSigner? = nil,
                                onMessage: @escaping @MainActor (RemoteLayerMessage) -> Void,
                                onClose: @escaping @MainActor (RemoteLayerChannel.CloseReason) -> Void) async throws -> SurfaceRegistration {
        stopped = false
        if self.once == nil { self.once = once }
        let handle = try await ensureStarted()
        guard generation >= 0 else { throw CancellationError() }
        if protocolVersion == 1, !surfaces.isEmpty { throw Failure.legacyHelperSupportsOneSurface }
        surfaces[id] = Endpoint(onMessage: onMessage, onClose: onClose)
        let proxy = SurfaceChannel(runtime: self, id: id, args: args)
        proxies[id] = proxy
        return SurfaceRegistration(channel: proxy, pid: handle.pid, preview: handle.preview, app: handle.app,
                                   standing: handle.standing, facts: handle.facts)
    }

    /// Explicitly stops the process. Surface sessions normally call
    /// `SurfaceChannel.close`, which leaves sibling surfaces alive.
    public func stop() {
        stopped = true
        background = false
        startTask?.cancel()
        startTask = nil
        channel?.send(.quit)
        channel?.close()
        channel = nil
        handle = nil
        processHelloSent = false
        for id in Array(surfaces.keys) { closeSurface(id: id, notify: false) }
        generation += 1
    }

    /// Terminates a crashed or hung helper and lets any remaining surfaces see
    /// the close before the supervisor starts it again.
    public func forceQuit() {
        guard let pid = handle?.pid, pid > 0 else { stop(); return }
        Darwin.kill(pid, SIGKILL)
    }

    /// Starts a helper that opted into `CMUXHelperBackground` before its first
    /// pane exists. The process-level hello has a zero-sized surface geometry
    /// and is replaced by the first real `surface.open`.
    public func startInBackground() async throws {
        background = true
        stopped = false
        _ = try await ensureStarted()
        guard opened.isEmpty, let channel else { return }
        let zero = RemoteLayerMessage.Geometry(width: 1, height: 1, screenX: 0, screenY: 0, scale: 1)
        let look = RemoteLayerMessage.Appearance(dark: false, background: "#000000", foreground: "#ffffff", accent: "#0a84ff")
        protocolVersion = nil
        _ = channel.send(.hello(.init(geometry: zero, appearance: look, focused: false, active: false,
                                  cmux: cmuxAccess(handle?.standing, facts: handle?.facts))))
        processHelloSent = true
    }

    fileprivate func send(_ message: RemoteLayerMessage) -> Bool { channel?.send(message) ?? false }

    fileprivate func sendAddressed(id: RemoteLayerSurfaceID, message: RemoteLayerMessage) -> Bool {
        guard let channel else { return false }
        if let protocolVersion {
            let outgoing = protocolVersion == 1 ? message : .surface(id: id, message: message)
            return channel.send(outgoing)
        }
        pendingMessages.append((id, message))
        return true
    }

    /// Sends an app-level lifecycle notification to the helper process.
    public func notify(_ lifecycle: RemoteLayerMessage.Lifecycle) {
        _ = channel?.send(.lifecycle(lifecycle))
    }

    /// Re-reads the same grant used by pane sessions and tells a background
    /// helper immediately when the person changes it.
    public func refreshAccess() async {
        guard let pid = handle?.pid, pid > 0 else { return }
        let (standing, facts) = await launcher.standing(of: pid)
        lastStanding = standing
        lastFacts = facts
        let level: RemoteLayerMessage.AccessLevel
        switch standing.helper?.access {
        case .control?: level = .control
        case .see?: level = .see
        case nil: level = .none
        }
        let access = RemoteLayerMessage.Access(access: level, blocked: standing.blocked, socket: facts?.socket,
                                               cli: facts?.cli, env: facts?.env)
        _ = channel?.send(.access(access))
        notify(.init(event: .accessChanged, access: access))
    }

    fileprivate func openSurface(id: RemoteLayerSurfaceID, args: [String], hello: RemoteLayerMessage.Hello) -> Bool {
        guard let channel else { return false }
        if !opened.contains(id) {
            opened.insert(id)
            opens[id] = .init(id: id, geometry: hello.geometry, appearance: hello.appearance,
                              focus: .init(focused: hello.focused), args: args)
            if protocolVersion == 1 {
                surfaceOpenSent.insert(id)
                var legacy = hello
                legacy.version = 1
                return channel.send(.hello(legacy))
            }
            if !processHelloSent {
                var processHello = hello
                processHello.version = remoteLayerProtocolVersion
                guard channel.send(.hello(processHello)) else { return false }
                processHelloSent = true
            }
            guard protocolVersion != nil else { return true }
            guard let open = opens[id] else { return false }
            surfaceOpenSent.insert(id)
            return channel.send(.surfaceOpen(open))
        }
        if protocolVersion == 1 { return channel.send(.hello(hello)) }
        return send(.surface(id: id, message: .hello(hello)))
    }

    fileprivate func closeSurface(id: RemoteLayerSurfaceID, notify: Bool = true) {
        guard surfaces.removeValue(forKey: id) != nil else { return }
        proxies.removeValue(forKey: id)
        opened.remove(id)
        opens.removeValue(forKey: id)
        surfaceOpenSent.remove(id)
        pendingMessages.removeAll { $0.0 == id }
        if notify { _ = channel?.send(.surfaceClose(.init(id: id))) }
        if surfaces.isEmpty && !background && !stopped { stop() }
    }

    private func ensureStarted() async throws -> RemoteLayerHelperHandle {
        if let handle { return handle }
        if let startTask { return try await startTask.value }
        let launcher = self.launcher
        let source = self.source
        let once = self.once
        let task = Task { try await launcher.start(source, once: once) }
        startTask = task
        defer { startTask = nil }
        let started = try await task.value
        guard !stopped else {
            Darwin.close(started.fd)
            throw CancellationError()
        }
        handle = started
        lastStanding = started.standing
        lastFacts = started.facts
        let generation = self.generation
        channel = RemoteLayerMainChannel(fd: started.fd, label: "cmux.remote-layer.helper-runtime",
                                         onMessage: { [weak self] message in
                                             guard let self, self.generation == generation else { return }
                                             self.receive(message)
                                         }, onClose: { [weak self] reason in
                                             guard let self, self.generation == generation else { return }
                                             self.closed(reason)
                                         })
        launcher.watchExit(of: started.pid) { [weak self] exit in
            MainDelivery().run { [weak self] in
                guard let self else { return }
                self.closed(.endOfStream)
                _ = exit
            }
        }
        restartBackoff.reset()
        return started
    }

    private func receive(_ message: RemoteLayerMessage) {
        switch message {
        case .surface(let id, _): surfaces[id]?.onMessage(message)
        case .surfaceState(let state): surfaces[state.id]?.onMessage(message)
        case .surfaceClose(let close): surfaces[close.id]?.onMessage(message)
        case .surfaceRequest(let request): onSurfaceRequest?(request)
        case .lifecycle(let lifecycle):
            onLifecycle?(lifecycle)
            for endpoint in surfaces.values { endpoint.onMessage(message) }
        case .ready(let ready):
            protocolVersion = supportedRemoteLayerProtocolVersions.contains(ready.version) ? ready.version : nil
            for endpoint in surfaces.values { endpoint.onMessage(message) }
            if protocolVersion == 2, let channel {
                for (id, open) in opens where !surfaceOpenSent.contains(id) {
                    if channel.send(.surfaceOpen(open)) { surfaceOpenSent.insert(id) }
                }
            }
            let queued = pendingMessages
            pendingMessages.removeAll()
            for (id, pending) in queued { _ = sendAddressed(id: id, message: pending) }
        default:
            // A v1 helper has no surface envelope. Preserve the old one-pane
            // behavior by delivering it to the first registered surface.
            if let endpoint = surfaces.values.first { endpoint.onMessage(message) }
        }
    }

    private func closed(_ reason: RemoteLayerChannel.CloseReason) {
        guard channel != nil else { return }
        channel = nil
        handle = nil
        protocolVersion = nil
        processHelloSent = false
        surfaceOpenSent.removeAll()
        pendingMessages.removeAll()
        for endpoint in surfaces.values { endpoint.onClose(reason) }
        processHelloSent = false
        guard !stopped, (!surfaces.isEmpty || background) else { return }
        let delay = restartBackoff.next()
        Task.detached(priority: .utility) { [weak self] in
            do {
                // wakeup-allow: the detached supervisor sleeps off the main actor before restarting a crashed helper.
                try await ContinuousClock().sleep(for: delay)
                WakeupLedger.shared.record("remote-layer.helper.restart", reason: "backoff")
            } catch { return }
            await self?.restartAfterBackoff()
        }
    }

    private func restartAfterBackoff() async {
        guard !stopped, (!surfaces.isEmpty || background) else { return }
        opened = Set(opens.keys)
        surfaceOpenSent.removeAll()
        protocolVersion = nil
        guard (try? await ensureStarted()) != nil, let channel else { return }
        if let first = opens.values.first {
            let hello = RemoteLayerMessage.Hello(geometry: first.geometry, appearance: first.appearance,
                                                 focused: first.focus.focused, active: true)
            _ = channel.send(.hello(hello))
            processHelloSent = true
        } else {
            let zero = RemoteLayerMessage.Geometry(width: 1, height: 1, screenX: 0, screenY: 0, scale: 1)
            let look = RemoteLayerMessage.Appearance(dark: false, background: "#000000", foreground: "#ffffff", accent: "#0a84ff")
            _ = channel.send(.hello(.init(geometry: zero, appearance: look, focused: false, active: false,
                                      cmux: cmuxAccess(lastStanding, facts: lastFacts))))
            processHelloSent = true
        }
    }

    private func cmuxAccess(_ standing: RemoteLayerHelperStanding?, facts: RemoteLayerCmuxFacts?) -> RemoteLayerMessage.CmuxAccess {
        let level: RemoteLayerMessage.AccessLevel
        switch standing?.helper?.access {
        case .control?: level = .control
        case .see?: level = .see
        case nil: level = .none
        }
        return .init(access: level, blocked: standing?.blocked, socket: facts?.socket, cli: facts?.cli, env: facts?.env)
    }
}
