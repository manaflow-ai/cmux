public import Foundation
import CmuxNextSettings
import Darwin
import CmuxNextWakeups
import CmuxNextCompat
import os

/// The app control socket: a Unix stream socket speaking the old app's
/// line protocol (one v2 JSON request per line, one JSON response line per
/// request, plus the v1 `ping` and `auth <password>` lines the CLI sends).
///
/// All socket IO runs on private dispatch queues and never on the main
/// thread. Each connection handles its requests in order on one task;
/// reads answer from the published snapshot and mutations go through the
/// router's bounded main-actor work queue. Per-connection inbound and
/// outbound buffers are capped, so a slow client only stalls itself.
///
/// Authorization follows the old `SocketControlMode` model: `cmuxOnly`
/// admits processes started inside this cmux (descended from this app or
/// from a process running one of `trustedExecutables`, the bundled cmux
/// binary that hosts every terminal), and `automation` admits the same user.
/// The socket file is always 0600.
public final class ControlSocketServer: Sendable {
    public struct Configuration: Sendable {
        public var path: String
        public var accessMode: ControlAccessMode
        /// Tightens and validates an existing parent as cmux's canonical state directory.
        public var protectStateDirectory: Bool
        /// Process whose descendants `.cmuxOnly` admits (default: this app).
        public var trustedAncestor: pid_t
        /// Executables whose processes' descendants `.cmuxOnly` also admits:
        /// the bundled `bin/cmux`, which runs the daemon and the terminal
        /// hosts that survive app and daemon restarts (real paths).
        public var trustedExecutables: Set<String>
        /// Longest accepted request line.
        public var maxLineBytes: Int
        /// Parsed request lines that may wait per connection before reading pauses.
        public var maxQueuedLinesPerConnection: Int
        /// Unsent response bytes per connection before the client is dropped. One reply
        /// longer than this is answered with a `response_too_large` error instead.
        public var maxOutboxBytesPerConnection: Int
        /// A symlink to `path` kept at the socket's old name, for tools that
        /// still use it; made only where nothing is, removed on stop.
        public var compatibilityLink: String?

        public init(
            path: String,
            accessMode: ControlAccessMode,
            protectStateDirectory: Bool = false,
            trustedAncestor: pid_t = getpid(),
            trustedExecutables: Set<String> = [],
            maxLineBytes: Int = 4 << 20,
            maxQueuedLinesPerConnection: Int = 64,
            maxOutboxBytesPerConnection: Int = 8 << 20,
            compatibilityLink: String? = nil
        ) {
            self.path = path
            self.accessMode = accessMode
            self.protectStateDirectory = protectStateDirectory
            self.trustedAncestor = trustedAncestor
            self.trustedExecutables = trustedExecutables
            self.maxLineBytes = maxLineBytes
            self.maxQueuedLinesPerConnection = maxQueuedLinesPerConnection
            self.maxOutboxBytesPerConnection = maxOutboxBytesPerConnection
            self.compatibilityLink = compatibilityLink
        }
    }

    public enum StartError: Error, Sendable, Equatable, CustomStringConvertible {
        case disabled
        case pathTooLong(String)
        /// Another live process owns the path. The server never steals it.
        case addressInUse(String)
        /// Something other than a socket, or another user's socket, is there.
        case pathOccupied(String)
        case system(call: String, errno: Int32)

        public var description: String {
            switch self {
            case .disabled: "the control socket is disabled (access mode off)"
            case .pathTooLong(let path): "socket path is too long: \(path)"
            case .addressInUse(let path): "another process is listening on \(path)"
            case .pathOccupied(let path): "\(path) exists and is not a stale socket owned by this user"
            case .system(let call, let code): "\(call) failed: \(String(cString: strerror(code)))"
            }
        }
    }

    public let configuration: Configuration
    public let router: ControlRouter
    private let acceptQueue = DispatchQueue(label: "com.cmuxterm.next.control.accept")
    private let state = Mutex(ServerState())

    struct ServerState {
        var listener: (any DispatchSourceRead)?
        /// The listening socket `listener` reads (the health check polls it).
        var listenerHandle: ListenerDescriptor?
        var socketIdentity: (dev: dev_t, ino: ino_t)?
        /// The `flock`ed owner lock beside the socket (``ownerLockPath(for:)``), held from start to stop.
        var ownerLock: Int32?
        /// Another live server's socket found at the path and left there (logged once, probed once).
        var leftAlone: (dev: dev_t, ino: ino_t)?
        /// Runs of the accept handler so far; the health check compares two readings.
        var acceptRuns: UInt64 = 0
        /// `acceptRuns` when the health check last found connections waiting (nil: none were).
        var stallSuspect: UInt64?
        var connections: [ControlConnectionID: ControlConnection] = [:]
        var nextConnection: UInt64 = 1
        /// Spacing of accept retries while descriptors are exhausted.
        var acceptBackoff = Backoff(initial: .milliseconds(50), maximum: .seconds(2))
        var acceptSuspended = false
        /// Answers `auth.session.request` (cmux NIGHTLY only; ``setSessionConsent(_:)``).
        var sessionConsent: SessionConsentResponder?
    }

    /// `accept(2)`, replaceable in tests.
    typealias AcceptCall = @Sendable (Int32) -> Int32
    /// `bind(2)`; tests wrap it to act while the socket file is created.
    typealias BindCall = @Sendable (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32
    private let acceptCall: AcceptCall
    let bindCall: BindCall
    private let acceptRetry = DemandTimer(owner: "ControlSocketServer.acceptRetry")
    /// The listener health check (``checkHealth()``): rides another wake in its last 20 s.
    private let health = DemandTimer(owner: "ControlSocketServer.health", early: .seconds(20))
    /// Spacing of health checks while nothing looks wrong.
    let healthInterval: Duration
    /// How long waiting connections must see no accept before the check calls the listener stalled.
    let stallConfirmation: Duration
    /// Puts the socket file back when something deletes it (``ControlSocketPathWatch``).
    private let pathWatch = Mutex<[ControlSocketPathWatch]>([])

    public convenience init(configuration: Configuration, router: ControlRouter) {
        self.init(configuration: configuration, router: router, accept: { accept($0, nil, nil) })
    }

    init(configuration: Configuration, router: ControlRouter, accept: @escaping AcceptCall,
         bind: @escaping BindCall = { Darwin.bind($0, $1, $2) },
         healthInterval: Duration = .seconds(30), stallConfirmation: Duration = .seconds(1)) {
        self.configuration = configuration
        self.router = router
        self.acceptCall = accept
        self.bindCall = bind
        self.healthInterval = healthInterval
        self.stallConfirmation = stallConfirmation
    }

    deinit {
        stop()
    }

    public var isRunning: Bool { state.withLock { $0.listener != nil } }

    /// Makes this socket answer `auth.session.request` with `responder`, ahead of the access mode, for
    /// connections accepted from now on (nil: the method is an unknown one again). Only cmux NIGHTLY sets
    /// one; ``SessionConsentResponder`` says who it asks the person about.
    public func setSessionConsent(_ responder: SessionConsentResponder?) {
        state.withLock { $0.sessionConsent = responder }
    }

    /// Open client connections.
    public var connectionCount: Int { state.withLock { $0.connections.count } }

    /// Binds and starts accepting. Throws instead of replacing a live socket: one that accepts, or one whose owner
    /// lock a live server holds (its backlog may be full, which a connect cannot tell from a dead socket).
    public func start() throws {
        guard configuration.accessMode != .off else { throw StartError.disabled }
        guard !isRunning else { return }
        let path = configuration.path
        try Self.makeStateDirectory(for: path, protectExisting: configuration.protectStateDirectory)
        let lock = try Self.takeOwnerLock(for: path)
        let listener: (source: any DispatchSourceRead, identity: (dev: dev_t, ino: ino_t)?, handle: ListenerDescriptor)
        do {
            // Holding the lock, no other server of this build serves the path: a refused socket there is stale.
            try Self.reclaimStalePath(path, ownerLockHeld: lock != nil)
            listener = try makeListener()
        } catch {
            if let lock { Self.releaseOwnerLock(lock, for: path) }
            throw error
        }
        let source = listener.source
        state.withLock {
            $0.listener = source
            $0.listenerHandle = listener.handle
            $0.socketIdentity = listener.identity
            $0.ownerLock = lock
            $0.leftAlone = nil
            $0.stallSuspect = nil
        }
        router.setTransportInfo(socketPath: path, accessMode: configuration.accessMode.rawValue)
        source.resume()
        scheduleHealthCheck(after: healthInterval)
        var watches = [ControlSocketPathWatch(path: path, queue: acceptQueue, isCurrent: { [weak self] info in self?.isCurrentEntry(info) ?? true }) { [weak self] in
            self?.restoreSocket() ?? true
        }]
        if let link = configuration.compatibilityLink {
            Self.makeLink(link, to: path)
            // The link yields to another app's live socket at its path: no /tmp watch for it.
            watches.append(ControlSocketPathWatch(path: link, queue: acceptQueue, yieldsToHeldPath: true) { Self.makeLink(link, to: path) })
        }
        pathWatch.withLock { $0 = watches }
        watches.forEach { $0.start() }
    }

    /// A listening socket bound at the configured path, its read source not yet resumed, the
    /// socket file's identity, and the listening descriptor.
    private func makeListener() throws -> (source: any DispatchSourceRead, identity: (dev: dev_t, ino: ino_t)?, handle: ListenerDescriptor) {
        let path = configuration.path
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw StartError.system(call: "socket", errno: errno) }
        var shouldClose = true
        defer { if shouldClose { close(descriptor) } }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)

        let capacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        guard path.utf8.count < capacity else { throw StartError.pathTooLong(path) }
        try bindSocket(descriptor, at: path, mode: configuration.accessMode.filePermissions, capacity: capacity)
        guard listen(descriptor, 64) == 0 else {
            let code = errno
            unlink(path)
            throw StartError.system(call: "listen", errno: code)
        }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)

        var info = stat()
        let identity = lstat(path, &info) == 0 ? (dev: info.st_dev, ino: info.st_ino) : nil
        let handle = ListenerDescriptor(descriptor)
        let source = makeReadSource(handle)
        shouldClose = false
        return (source, identity, handle)
    }

    /// The accept source of `listener`: its cancel closes the descriptor unless a newer source took it over.
    private func makeReadSource(_ listener: ListenerDescriptor) -> any DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: listener.value, queue: acceptQueue)
        source.setEventHandler { [weak self] in self?.acceptPending(listener: listener.value) }
        source.setCancelHandler { if !listener.handedOver.load(ordering: .acquiring) { close(listener.value) } }
        return source
    }

    /// On `acceptQueue`, after a confirmed stall: a new read source for the same listening socket replaces the one
    /// whose handler stopped running. The socket, its file and its waiting connections stay.
    private func replaceAcceptSource(of listener: ListenerDescriptor) {
        let handle = ListenerDescriptor(listener.value)
        let fresh = makeReadSource(handle)
        let old: (any DispatchSourceRead)? = state.withLock { state in
            guard let old = state.listener, state.listenerHandle === listener else { return nil }
            if state.acceptSuspended { old.resume() }  // a suspended source never runs its cancel handler
            state.acceptSuspended = false
            listener.handedOver.store(true, ordering: .releasing)
            fresh.resume()  // resumed before it is published: stop() may cancel it from another thread
            state.listener = fresh
            state.listenerHandle = handle
            return old
        }
        guard let old else {
            // Stopped or swapped meanwhile: the new source must not close a descriptor it never owned.
            handle.handedOver.store(true, ordering: .releasing)
            fresh.resume()  // cancel needs an active source
            fresh.cancel()
            return
        }
        old.cancel()
    }

    /// Whether `info` (what is at the path) is this server's socket file, or (`orLeftAlone`) another live server's
    /// socket it already left there, which the path watch does not probe again on every event.
    private func isCurrentEntry(_ info: stat, orLeftAlone: Bool = true) -> Bool {
        state.withLock { state in
            guard state.listener != nil else { return true }
            if let own = state.socketIdentity, own.dev == info.st_dev, own.ino == info.st_ino { return true }
            if orLeftAlone, let other = state.leftAlone, other.dev == info.st_dev, other.ino == info.st_ino { return true }
            return false
        }
    }

    /// Binds a new listener at the path ``ControlSocketPathWatch`` found
    /// missing, or holding a socket file that is not this server's, and
    /// returns whether the path is settled. A socket put over the path that
    /// nothing accepts on (and, while this server holds the owner lock, no
    /// other server of this build owns) is removed first: before, the server
    /// kept listening on a file no longer at its path and every connect met
    /// the dead one. A socket that accepts, a file that is not a socket, or
    /// another user's entry is left there (logged once). The bind's
    /// `RENAME_EXCL` loses to anyone who created the path meanwhile. Runs on
    /// `acceptQueue`, the queue of the old listener's accept handler, so the
    /// swap never races an accept pausing on descriptor exhaustion.
    private func restoreSocket() -> Bool {
        guard isRunning else { return true }
        let path = configuration.path
        var info = stat()
        if lstat(path, &info) == 0 {
            if isCurrentEntry(info, orLeftAlone: false) { return true }
            guard Self.isDeadSocket(path, info) else {
                let known = state.withLock { state -> Bool in
                    defer { state.leftAlone = (info.st_dev, info.st_ino) }
                    return state.leftAlone.map { $0.dev == info.st_dev && $0.ino == info.st_ino } ?? false
                }
                if !known {
                    controlSocketLog.error("control socket \(path, privacy: .public): another entry holds the path and is not a dead socket; left alone")
                }
                return true
            }
            controlSocketLog.error("control socket \(path, privacy: .public): a dead socket was put over the path; binding it again")
            unlink(path)
        } else if errno == ENOENT {
            controlSocketLog.error("control socket \(path, privacy: .public): the socket file is gone; binding it again")
        }
        guard let made = try? makeListener() else { return false }
        let (source, identity, handle) = made
        let old: (any DispatchSourceRead)? = state.withLock { state in
            guard let old = state.listener else { return nil }  // stopped meanwhile
            if state.acceptSuspended { old.resume() }  // a suspended source never runs its cancel handler
            state.acceptSuspended = false
            state.acceptBackoff.reset()
            // Resumed before it is published: stop() may cancel it from another
            // thread, and an inactive source must never be cancelled or released.
            source.resume()
            state.listener = source
            state.listenerHandle = handle
            state.socketIdentity = identity
            state.leftAlone = nil
            state.stallSuspect = nil
            return old
        }
        guard let old else {
            source.resume()  // never resumed above; cancel needs an active source to close the fd
            source.cancel()
            Self.unlinkIfOwn(configuration.path, identity)
            return true
        }
        acceptRetry.cancel()
        WakeupLedger.shared.record("ControlSocketServer.restore", reason: "socket file restored")
        old.cancel()
        return true
    }

    /// Closes the listener and every connection, then binds the socket again
    /// at the same path and mode (Restart CLI Listener). Throws what
    /// ``start()`` throws, leaving the server stopped.
    public func restart() throws {
        stop()
        try start()
    }

    /// Stops accepting, closes every connection, and removes the socket file
    /// if it is still the one this server created.
    public func stop() {
        acceptRetry.cancel()
        health.cancel()
        pathWatch.withLock { watches in
            watches.forEach { $0.stop() }
            watches = []
        }
        let (listener, identity, connections, lock) = state.withLock { state in
            let result = (state.listener, state.socketIdentity, Array(state.connections.values), state.ownerLock)
            // A suspended source never runs its cancel handler (the listener fd would leak).
            if state.acceptSuspended { state.listener?.resume() }
            state.acceptSuspended = false
            state.listener = nil
            state.listenerHandle = nil
            state.socketIdentity = nil
            state.ownerLock = nil
            state.leftAlone = nil
            state.stallSuspect = nil
            state.connections = [:]
            return result
        }
        guard listener != nil || !connections.isEmpty || lock != nil else { return }
        listener?.cancel()
        connections.forEach { $0.close() }
        Self.unlinkIfOwn(configuration.path, identity)
        // After the socket file: a server that takes the lock next finds the path free.
        if let lock { Self.releaseOwnerLock(lock, for: configuration.path) }
        if let link = configuration.compatibilityLink { Self.unlinkLink(link, to: configuration.path) }
    }

    // MARK: - Accepting

    private func pauseAccepting(errno code: Int32) {
        let pause: (delay: Duration, first: Bool)? = state.withLock { state in
            guard let listener = state.listener, !state.acceptSuspended else { return nil }
            state.acceptSuspended = true
            listener.suspend()
            let first = state.acceptBackoff.attempt == 0
            return (state.acceptBackoff.next(), first)
        }
        guard let pause else { return }
        let delay = pause.delay
        if pause.first {
            let reason = String(cString: strerror(code))
            controlSocketLog.error("control socket accept failed: \(reason, privacy: .public); accepting again with backoff")
        }
        WakeupLedger.shared.record("ControlSocketServer.accept", reason: "descriptor exhaustion")
        acceptRetry.schedule(after: delay) { [weak self] in self?.resumeAccepting() }
    }

    private func resumeAccepting() {
        state.withLock { state in
            guard state.acceptSuspended else { return }
            state.acceptSuspended = false
            state.listener?.resume()
        }
    }

    // MARK: - Health

    /// Runs ``checkHealth()`` on the accept queue after `delay`.
    private func scheduleHealthCheck(after delay: Duration) {
        let queue = acceptQueue
        health.schedule(after: delay, reason: "listener health") { [weak self] in
            queue.async { [weak self] in self?.checkHealth() }
        }
    }

    /// The backstop for a listener that stops answering while the app runs (cmux NIGHTLY, 2026-12-02: its
    /// accept handler stopped running, 64 of 64 connections waited in the backlog, and every connect was refused
    /// until the app quit). Every ``healthInterval`` (riding another wake when one comes), on the accept queue:
    /// - the socket file must still be this server's (a path event the watch missed): else ``restoreSocket()``;
    /// - a listener paused on an accept failure must have its retry pending: else it accepts again;
    /// - connections waiting in the backlog (one `poll`) must see the accept handler run within
    ///   ``stallConfirmation``: else the check accepts them itself, and logs the stall with what it saw.
    /// One `lstat` and one `poll` per check; the confirmation wake comes only while connections wait.
    private func checkHealth() {
        dispatchPrecondition(condition: .onQueue(acceptQueue))
        guard isRunning else { return }
        let path = configuration.path
        // Another server's socket left at the path is looked at again here (it may have died since).
        var info = stat()
        if lstat(path, &info) == 0 {
            if !isCurrentEntry(info, orLeftAlone: false) { _ = restoreSocket() }
        } else if errno == ENOENT {
            _ = restoreSocket()
        }
        let (listener, suspended, runs, suspect) = state.withLock {
            ($0.listenerHandle, $0.acceptSuspended, $0.acceptRuns, $0.stallSuspect)
        }
        guard let listener else { return }  // stopped meanwhile
        if suspended {
            if !acceptRetry.isScheduled {
                controlSocketLog.fault("control socket \(path, privacy: .public): the listener stayed paused with no retry pending; accepting again")
                resumeAccepting()
            }
            scheduleHealthCheck(after: healthInterval)
            return
        }
        guard Self.hasWaitingConnection(listener.value) else {
            state.withLock { $0.stallSuspect = nil }
            scheduleHealthCheck(after: healthInterval)
            return
        }
        guard let suspect, suspect == runs else {
            // Waiting now; a normal accept runs within milliseconds. Look again after the confirmation window.
            state.withLock { $0.stallSuspect = runs }
            scheduleHealthCheck(after: stallConfirmation)
            return
        }
        controlSocketLog.fault("control socket \(path, privacy: .public): connections waited \(self.stallConfirmation, privacy: .public) with no accept: the listener's read source stopped firing; a new one takes over")
        WakeupLedger.shared.record("ControlSocketServer.health", reason: "accept stalled")
        state.withLock { $0.stallSuspect = nil }
        replaceAcceptSource(of: listener)
        acceptPending(listener: listener.value)
        scheduleHealthCheck(after: healthInterval)
    }

    #if DEBUG
    /// Tests: the listener's read source stops firing without the server knowing, as cmux NIGHTLY's did on
    /// 2026-12-02. The listening socket stays open and keeps queueing connections.
    func silenceAcceptSourceForTesting() {
        state.withLock { state in
            state.listenerHandle?.handedOver.store(true, ordering: .releasing)
            state.listener?.cancel()
        }
    }

    /// Tests: the listener paused on an accept failure and its retry was lost.
    func pauseAcceptingWithoutRetryForTesting() {
        state.withLock { state in
            guard let listener = state.listener, !state.acceptSuspended else { return }
            state.acceptSuspended = true
            listener.suspend()
        }
    }
    #endif

    /// Whether a connection waits in `listener`'s backlog (a zero-timeout `poll`).
    private static func hasWaitingConnection(_ listener: Int32) -> Bool {
        let readable = Int16(truncatingIfNeeded: POLLIN)
        var entry = pollfd(fd: listener, events: readable, revents: 0)
        return poll(&entry, 1, 0) == 1 && entry.revents & readable != 0
    }

    /// Accepts every waiting connection. The listener is non-blocking and
    /// its read source level-triggered, so each exit path either drained
    /// the backlog (EAGAIN: wait for readiness) or stops the source: a
    /// failure that leaves the connection queued (EMFILE, ENFILE, ENOBUFS,
    /// ENOMEM) suspends it and resumes after a capped backoff; retrying at
    /// once would spin at 100% CPU until descriptors free up.
    private func acceptPending(listener: Int32) {
        state.withLock { $0.acceptRuns &+= 1 }
        // wakeup-allow: drains the accept backlog; EAGAIN returns (readiness), other failures pause with Backoff
        while true {
            let client = acceptCall(listener)
            if client < 0 {
                switch errno {
                case EINTR, ECONNABORTED, EPROTO:
                    continue // this connection is gone; try the next one
                case EAGAIN:
                    return // backlog drained; the source fires on the next one
                case let code:
                    pauseAccepting(errno: code)
                    return
                }
            }
            state.withLock { $0.acceptBackoff.reset() }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            var noSigPipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK)
            let peer = Self.peer(of: client)
            let consent = state.withLock { $0.sessionConsent }
            let authorizer = ControlAuthorizer(configuration: configuration, peer: peer, consent: consent)
            let limits = ControlConnection.Limits(
                maxLineBytes: configuration.maxLineBytes,
                maxQueuedLines: configuration.maxQueuedLinesPerConnection,
                maxOutboxBytes: configuration.maxOutboxBytesPerConnection
            )
            let id = state.withLock { state -> ControlConnectionID in
                defer { state.nextConnection += 1 }
                return ControlConnectionID(rawValue: state.nextConnection)
            }
            let connection = ControlConnection(id: id, descriptor: client, limits: limits)
            state.withLock { $0.connections[id] = connection }
            connection.onClosed = { [weak self] in
                _ = self?.state.withLock { $0.connections.removeValue(forKey: id) }
                // A request still waiting for this client (a confirmation sheet) ends now.
                ControlConnectionClosures.shared.closed(id)
            }
            let router = self.router
            connection.start { lines in
                var authorizer = authorizer
                for await line in lines {
                    if let request = authorizer.eventStreamRequest(line) {
                        // A stream owns the connection until the client hangs up.
                        await router.streamEvents(request, emit: { connection.send($0) }, hangup: { await connection.hangup() })
                        break
                    }
                    let (response, keepOpen) = await authorizer.respond(to: line, router: router, connection: id)
                    if let response { connection.send(Self.fitting(response, request: line, limit: limits.maxOutboxBytes)) }
                    connection.lineConsumed()
                    if !keepOpen { break }
                }
                connection.close()
            }
        }
    }

    /// `response`, or, when that one line alone is longer than the outbox cap, a `response_too_large` error for the
    /// same request that names the cap. Such a line could never be sent: the connection would drop it by closing, and
    /// the client would read only EOF, with nothing saying why. A client that stops reading is still disconnected once
    /// its unsent replies pass the cap (`ControlConnection.send`).
    static func fitting(_ response: String, request: String, limit: Int) -> String {
        let bytes = response.utf8.count + 1
        guard bytes > limit else { return response }
        let line = ControlAuthorizer.unwrapEnvelopes(request.trimmingCharacters(in: .whitespacesAndNewlines))
        let id = try? ControlWire.decode(line).get().id
        let error = ControlError(
            code: "response_too_large",
            message: ControlStrings.format("control.error.responseTooLarge",
                                           "Response of %1$lld bytes is over the %2$lld-byte limit for one reply; ask for less", bytes, limit),
            data: ["bytes": JSONValue(bytes), "limit": JSONValue(limit)]
        )
        return ControlWire.encode(id: id, error: error)
    }

    struct Peer: Sendable {
        var pid: pid_t?
        var uid: uid_t?
        /// The uid and audit token `auth.session.request` checks.
        var consent: SessionConsentPeer?
    }

    static func peer(of descriptor: Int32) -> Peer {
        var uid: uid_t = 0
        var gid: gid_t = 0
        let hasUID = getpeereid(descriptor, &uid, &gid) == 0
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        let hasPID = getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0
        return Peer(pid: hasPID ? pid : nil, uid: hasUID ? uid : nil, consent: SessionConsentPeer(connection: descriptor))
    }
}

/// A listening descriptor and whether a newer read source took it over (then the old source's cancel leaves it open).
final class ListenerDescriptor: Sendable {
    let value: Int32
    let handedOver = Atomic<Bool>(false)

    init(_ value: Int32) { self.value = value }
}

private let controlSocketLog = Logger(subsystem: "com.cmuxterm.app.next", category: "control-socket")
