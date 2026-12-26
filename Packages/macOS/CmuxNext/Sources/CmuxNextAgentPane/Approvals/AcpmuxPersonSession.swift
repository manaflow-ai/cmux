import CmuxNextWakeups
import Foundation

/// Internal seam over ``AcpmuxPersonLine`` so ``AcpmuxPersonSession`` can be tested deterministically
/// without a live daemon socket.
@MainActor
protocol AcpmuxPersonSessionLine: AnyObject {
    var isClosed: Bool { get }
    var isPerson: Bool { get }
    var capabilities: Set<String> { get }
    var lastError: String? { get }
    var lastErrorCode: Int? { get }
    var lastErrorReason: String? { get }
    var notPersonReason: AcpmuxPersonLine.NotPerson? { get }
    var foreignPeerPath: String? { get }
    func clearDeadline()
    func call(_ method: String, _ params: [String: Any],
              through gate: (@Sendable (() -> Void) -> Bool)?,
              deadline: Duration?) async -> [String: Any]?
    func pending(of session: String) async -> [[String: Any]]
    func ownPending(of session: String, chiefHomeID: String?) async -> [[String: Any]]
    func close()
}

extension AcpmuxPersonLine: AcpmuxPersonSessionLine {}

/// A caller-owned persistent proven person-line session (``AcpmuxPersonLine``) that reuses one
/// initialized + `_acpmux/person_prove`-verified Unix socket across periodic or bursty calls instead
/// of opening a fresh socket and running `initialize` + `_acpmux/person_prove` on every request.
///
/// Zero global singletons: each feature owns its own session. When a request is already in flight,
/// concurrent callers fall back to a one-shot line so tight-deadline reads never block. Idle sockets
/// close automatically after ``idleTimeout`` via ``DemandTimer``.
@MainActor
public final class AcpmuxPersonSession {
    struct Key: Equatable {
        let socketPath: String
        let enrolling: Bool
        let allowForeign: Bool
    }

    typealias Opener = @MainActor (_ environment: AcpmuxEnvironment, _ enrolling: Bool,
                                   _ allowForeign: Bool, _ deadline: Duration) async -> Result<any AcpmuxPersonSessionLine, AcpmuxPersonLine.OpenFailure>

    private struct Live {
        let key: Key
        let line: any AcpmuxPersonSessionLine
    }

    private let idleTimeout: Duration
    private let opener: Opener
    private let idleTimer = DemandTimer(owner: "acpmux.person-session")
    private var live: Live?
    private var busy = false

    public init(idleTimeout: Duration = .seconds(360)) {
        self.idleTimeout = idleTimeout
        self.opener = Self.defaultOpener
    }

    init(idleTimeout: Duration, opener: @escaping Opener) {
        self.idleTimeout = idleTimeout
        self.opener = opener
    }

    /// Closes any cached connection and cancels the idle timer.
    public func invalidate() {
        idleTimer.cancel()
        resetLive()
    }

    /// Borrows a proven person line for `environment` (or falls back to one-shot when busy).
    /// Callers MUST call ``AcpmuxPersonLease/close()`` (e.g. via `defer`) to return the line.
    public func open(_ environment: AcpmuxEnvironment,
                     deadline: Duration = .seconds(5)) async -> AcpmuxPersonLease? { // timeout: matches AcpmuxPersonLine.open default local Unix-socket deadline
        try? await acquire(environment, enrolling: false, allowForeign: false, deadline: deadline).get()
    }

    /// Borrows a proven person line using ``AcpmuxPersonLine/connectEnrolling(_:deadline:)`` semantics.
    public func connectEnrolling(_ environment: AcpmuxEnvironment,
                                 deadline: Duration = .seconds(5)) async -> Result<AcpmuxPersonLease, AcpmuxPersonLine.OpenFailure> { // timeout: matches AcpmuxPersonLine.connect default local Unix-socket deadline
        await acquire(environment, enrolling: true, allowForeign: true, deadline: deadline)
    }

    /// Executes one RPC on the reused line (transparently reconnecting once on stale/EOF socket).
    public func call(_ environment: AcpmuxEnvironment, method: String, params: [String: Any],
                     enrolling: Bool = false, deadline: Duration = .seconds(5)) async -> [String: Any]? { // timeout: matches AcpmuxPersonLine.open default local Unix-socket deadline
        let opened = await acquire(environment, enrolling: enrolling, allowForeign: enrolling, deadline: deadline)
        guard case .success(let lease) = opened else { return nil }
        defer { lease.close() }
        return await lease.call(method, params)
    }

    private func acquire(_ environment: AcpmuxEnvironment, enrolling: Bool, allowForeign: Bool,
                         deadline: Duration) async -> Result<AcpmuxPersonLease, AcpmuxPersonLine.OpenFailure> {
        let key = Key(socketPath: environment.socketPath, enrolling: enrolling, allowForeign: allowForeign)
        if busy {
            return await openOneShot(environment, key: key, deadline: deadline)
        }
        busy = true
        idleTimer.cancel()
        if let current = live {
            if current.key == key && !current.line.isClosed {
                return .success(AcpmuxPersonLease(
                    session: self, environment: environment, key: key,
                    line: current.line, callDeadline: deadline, pooled: true, reused: true
                ))
            }
            resetLive()
        }
        let opened = await opener(environment, enrolling, allowForeign, deadline)
        switch opened {
        case .success(let line):
            line.clearDeadline()
            if Self.isCacheable(line) {
                live = Live(key: key, line: line)
                return .success(AcpmuxPersonLease(
                    session: self, environment: environment, key: key,
                    line: line, callDeadline: deadline, pooled: true, reused: false
                ))
            }
            busy = false
            return .success(AcpmuxPersonLease(
                session: nil, environment: environment, key: key,
                line: line, callDeadline: deadline, pooled: false, reused: false
            ))
        case .failure(let failure):
            busy = false
            return .failure(failure)
        }
    }

    private func openOneShot(_ environment: AcpmuxEnvironment, key: Key,
                             deadline: Duration) async -> Result<AcpmuxPersonLease, AcpmuxPersonLine.OpenFailure> {
        let opened = await opener(environment, key.enrolling, key.allowForeign, deadline)
        return opened.map { line in
            AcpmuxPersonLease(session: nil, environment: environment, key: key,
                              line: line, callDeadline: deadline, pooled: false, reused: false)
        }
    }

    fileprivate func reconnect(environment: AcpmuxEnvironment, key: Key,
                               deadline: Duration) async -> (any AcpmuxPersonSessionLine)? {
        resetLive()
        guard case .success(let line) = await opener(environment, key.enrolling, key.allowForeign, deadline) else {
            return nil
        }
        line.clearDeadline()
        if Self.isCacheable(line) {
            live = Live(key: key, line: line)
        }
        return line
    }

    fileprivate func release(_ line: any AcpmuxPersonSessionLine, key: Key) {
        if line.isClosed || !Self.isCacheable(line) {
            if live?.line === line { live = nil }
            line.close()
        } else if live?.line !== line {
            resetLive()
            live = Live(key: key, line: line)
        }
        busy = false
        scheduleIdleClose()
    }

    private func resetLive() {
        if let current = live {
            live = nil
            current.line.close()
        }
    }

    private func scheduleIdleClose() {
        guard live != nil else { return }
        idleTimer.schedule(after: idleTimeout) { @MainActor [weak self] in
            guard let self, !self.busy else { return }
            self.resetLive()
        }
    }

    /// Cache only lines proven as the person or validated foreign daemons; an unproven own-daemon line
    /// stays one-shot so a later enrollment attempt can establish proof.
    private static func isCacheable(_ line: any AcpmuxPersonSessionLine) -> Bool {
        line.isPerson || line.foreignPeerPath != nil
    }

    private static let defaultOpener: Opener = { environment, enrolling, allowForeign, deadline in
        let result: Result<AcpmuxPersonLine, AcpmuxPersonLine.OpenFailure> = if enrolling {
            await AcpmuxPersonLine.connectEnrolling(environment, deadline: deadline)
        } else {
            await AcpmuxPersonLine.connect(environment, allowForeign: allowForeign, deadline: deadline)
        }
        return result.map { $0 as any AcpmuxPersonSessionLine }
    }
}

/// One borrowed (or one-shot fallback) handle from ``AcpmuxPersonSession``. Calling ``close()`` returns
/// a healthy pooled line to its session rather than tearing down the Unix socket.
@MainActor
public final class AcpmuxPersonLease: AgentDialogLine {
    private weak var session: AcpmuxPersonSession?
    private let environment: AcpmuxEnvironment?
    private let key: AcpmuxPersonSession.Key?
    private var line: any AcpmuxPersonSessionLine
    private let callDeadline: Duration
    private let pooled: Bool
    private var reused: Bool
    private var released = false

    init(session: AcpmuxPersonSession?, environment: AcpmuxEnvironment, key: AcpmuxPersonSession.Key,
         line: any AcpmuxPersonSessionLine, callDeadline: Duration, pooled: Bool, reused: Bool) {
        self.session = session
        self.environment = environment
        self.key = key
        self.line = line
        self.callDeadline = callDeadline
        self.pooled = pooled
        self.reused = reused
    }

    /// Wraps a one-shot ``AcpmuxPersonLine`` as a non-pooled lease (closing closes the underlying line).
    public init(_ line: AcpmuxPersonLine) {
        self.session = nil
        self.environment = nil
        self.key = nil
        self.line = line
        self.callDeadline = .seconds(5) // timeout: matches AcpmuxPersonLine.open default local Unix-socket deadline
        self.pooled = false
        self.reused = false
    }

    public var isPerson: Bool { line.isPerson }
    public var capabilities: Set<String> { line.capabilities }
    public var lastError: String? { line.lastError }
    public var lastErrorCode: Int? { line.lastErrorCode }
    public var lastErrorReason: String? { line.lastErrorReason }
    public var notPersonReason: AcpmuxPersonLine.NotPerson? { line.notPersonReason }
    public var foreignPeerPath: String? { line.foreignPeerPath }

    public func call(_ method: String, _ params: [String: Any]) async -> [String: Any]? {
        await call(method, params, through: nil)
    }

    public func call(_ method: String, _ params: [String: Any],
                     through gate: (@Sendable (() -> Void) -> Bool)?) async -> [String: Any]? {
        await call(method, params, through: gate, goesOnUnproven: false)
    }

    /// `goesOnUnproven`: a read may continue on a new connection that did not prove the person. Any other call goes
    /// only where the proof its caller saw (``isPerson``) still holds, so ``isPerson`` answers for the call after it.
    private func call(_ method: String, _ params: [String: Any], through gate: (@Sendable (() -> Void) -> Bool)?,
                      goesOnUnproven: Bool) async -> [String: Any]? {
        guard !released else { return nil }
        let proven = line.isPerson
        let deadline: Duration? = pooled ? callDeadline : nil
        if let result = await line.call(method, params, through: gate, deadline: deadline) {
            reused = false
            return result
        }
        // Only retry once on an ungated call over a reused pooled line that closed due to transport
        // EOF/restart (no JSON-RPC error). Gated writes carry single-use tickets and are never retried.
        guard gate == nil, pooled, reused, line.isClosed, line.lastError == nil,
              let session, let environment, let key else {
            return nil
        }
        reused = false
        guard let fresh = await session.reconnect(environment: environment, key: key, deadline: callDeadline) else {
            return nil
        }
        line = fresh
        guard fresh.isPerson || !proven || goesOnUnproven else { return nil }
        return await fresh.call(method, params, through: nil, deadline: callDeadline)
    }

    /// What is pending, on any connection: a deny needs no person.
    private func info(of sessionID: String) async -> [String: Any]? {
        await call("_acpmux/info", ["sessionId": sessionID], through: nil, goesOnUnproven: true)
    }

    func pending(of sessionID: String) async -> [[String: Any]] {
        (await info(of: sessionID))?["pending"] as? [[String: Any]] ?? []
    }

    func ownPending(of sessionID: String, chiefHomeID: String? = nil) async -> [[String: Any]] {
        guard let info = await info(of: sessionID), info["peer"] == nil else { return [] }
        if let chiefHomeID, !AcpmuxPersonLine.isOwnerSubagent(info, session: sessionID, home: chiefHomeID) { return [] }
        return info["pending"] as? [[String: Any]] ?? []
    }

    public func close() {
        guard !released else { return }
        released = true
        if pooled, let session, let key {
            session.release(line, key: key)
        } else {
            line.close()
        }
    }
}
