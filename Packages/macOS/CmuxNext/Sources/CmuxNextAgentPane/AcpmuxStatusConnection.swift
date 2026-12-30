import CmuxEgress
import CmuxNextWakeups
import Foundation
import Network
import os

/// Reuses a single initialized Unix-socket JSON-RPC connection per daemon `socketPath` for
/// repeated read-only calls (`_acpmux/status`, `_acpmux/web_modes`) instead of opening a fresh
/// socket and `initialize` handshake on every poll. Owned by its caller (no global singleton).
actor AcpmuxStatusPool {
    /// One transport paired with its teardown hook so timeouts, cancellations and idle closes
    /// cancel the underlying Unix socket cleanly.
    nonisolated struct ManagedTransport: Sendable {
        let transport: any AcpmuxRPCTransport
        let close: @Sendable () -> Void
    }

    typealias TransportFactory = @Sendable (String) throws -> ManagedTransport

    private let factory: TransportFactory
    private let idleTimeout: Duration
    private var sessions: [String: AcpmuxStatusSession] = [:]

    init(idleTimeout: Duration = .seconds(60), factory: @escaping TransportFactory = AcpmuxStatusPool.defaultFactory) {
        self.idleTimeout = idleTimeout
        self.factory = factory
    }

    static func defaultFactory(socketPath: String) throws -> AcpmuxStatusPool.ManagedTransport {
        let connection = CmuxEgress.connection(to: try AcpmuxStatusClient.unixEndpoint(socketPath), using: .tcp,
                                               site: "CmuxNextAgentPane.AcpmuxStatusClient")
        return AcpmuxStatusPool.ManagedTransport(transport: AcpmuxSocketTransport(connection: connection),
                                      close: { connection.cancel() })
    }

    nonisolated func call(socketPath: String, method: String = "_acpmux/status", params: [String: any Sendable] = [:],
                          deadline: Duration?, detailed: Bool = false, limit: Int = 1 << 20) async throws -> [String: Any] {
        try await callBox(socketPath: socketPath, method: method, params: params, deadline: deadline,
                          detailed: detailed, limit: limit).value
    }

    private func callBox(socketPath: String, method: String, params: [String: any Sendable],
                         deadline: Duration?, detailed: Bool, limit: Int) async throws -> ResultBox {
        let session = session(for: socketPath)
        return try await session.callBox(method: method, params: params, deadline: deadline, detailed: detailed, limit: limit)
    }

    func invalidate(socketPath: String) async {
        guard let session = sessions.removeValue(forKey: socketPath) else { return }
        await session.invalidate()
    }

    private func session(for socketPath: String) -> AcpmuxStatusSession {
        if let existing = sessions[socketPath] { return existing }
        let created = AcpmuxStatusSession(socketPath: socketPath, idleTimeout: idleTimeout, factory: factory)
        sessions[socketPath] = created
        return created
    }
}

/// Serializes read-only JSON-RPC calls over one initialized transport for a single `socketPath`.
/// Concurrent callers while a request is already in flight fall back to a one-shot connection so
/// tight-deadline probes never block behind a slower read.
public actor AcpmuxStatusSession {
    /// Thread-safe handle to cancel whichever socket a call is currently using when its deadline
    /// or task cancellation fires. Keeps the closure inside a struct so the lock never re-wraps
    /// it (#40144).
    private nonisolated final class CancelHandle: Sendable {
        private struct Box {
            var close: (@Sendable () -> Void)?
            var cancelled = false
        }

        private let state = OSAllocatedUnfairLock(initialState: Box())
        var isCancelled: Bool { state.withLock(\.cancelled) }

        func set(_ close: (@Sendable () -> Void)?) {
            let immediate = state.withLock { box -> (@Sendable () -> Void)? in
                if box.cancelled { return close }
                box.close = close
                return nil
            }
            immediate?()
        }

        func cancel() {
            let fn = state.withLock { box -> (@Sendable () -> Void)? in
                box.cancelled = true
                let copy = box.close
                box.close = nil
                return copy
            }
            fn?()
        }
    }

    private enum ProtocolFailure: Error {
        case server(any Error)
        case framing(any Error)
    }

    private struct Live {
        let managed: AcpmuxStatusPool.ManagedTransport
        var nextID: Int
        var buffer: Data
    }

    private let socketPath: String
    private let idleTimeout: Duration
    private let factory: AcpmuxStatusPool.TransportFactory
    private let idleTimer = DemandTimer(owner: "acpmux-status-session-idle")
    private var live: Live?
    private var busy = false

    public init(socketPath: String, idleTimeout: Duration = .seconds(60)) {
        self.socketPath = socketPath
        self.idleTimeout = idleTimeout
        self.factory = AcpmuxStatusPool.defaultFactory
    }

    init(socketPath: String, idleTimeout: Duration, factory: @escaping AcpmuxStatusPool.TransportFactory) {
        self.socketPath = socketPath
        self.idleTimeout = idleTimeout
        self.factory = factory
    }

    public func invalidate() {
        idleTimer.cancel()
        resetLive()
    }

    nonisolated func call(method: String, params: [String: any Sendable] = [:], deadline: Duration?,
                          detailed: Bool = false, limit: Int = 1 << 20) async throws -> [String: Any] {
        try await callBox(method: method, params: params, deadline: deadline, detailed: detailed, limit: limit).value
    }

    func callBox(method: String, params: [String: any Sendable] = [:], deadline: Duration?,
                 detailed: Bool = false, limit: Int = 1 << 20) async throws -> ResultBox {
        // Never block a concurrent caller behind an in-flight read on the shared socket.
        if busy {
            return ResultBox(try await oneShot(method: method, params: params, deadline: deadline,
                                               detailed: detailed, limit: limit))
        }
        busy = true
        idleTimer.cancel()
        defer {
            busy = false
            scheduleIdleClose()
        }
        let cancelHandle = CancelHandle()
        let operation: @Sendable () async throws -> ResultBox = {
            try await self.perform(method: method, params: params, detailed: detailed,
                                   limit: limit, cancelHandle: cancelHandle)
        }
        guard let deadline else {
            return try await withTaskCancellationHandler(operation: operation, onCancel: { cancelHandle.cancel() })
        }
        return try await withAgentPaneDeadline(deadline, label: "acpmux \(method)",
                                               onTimeout: { cancelHandle.cancel() }, operation)
    }

    private func perform(method: String, params: [String: any Sendable], detailed: Bool, limit: Int,
                         cancelHandle: CancelHandle) async throws -> ResultBox {
        defer { cancelHandle.set(nil) }
        // Try the existing initialized socket once; on transport error (daemon restarted or idle
        // close), transparently reconnect and initialize once. Framed JSON-RPC errors keep the
        // healthy socket alive without reconnecting or retrying.
        if let existing = live {
            cancelHandle.set(existing.managed.close)
            do {
                return ResultBox(try await sendOnExisting(existing, method: method, params: params,
                                                          detailed: detailed, limit: limit))
            } catch ProtocolFailure.server(let error) {
                throw error
            } catch ProtocolFailure.framing(let error) {
                resetLive()
                throw error
            } catch {
                resetLive()
                if Task.isCancelled || cancelHandle.isCancelled { throw error }
            }
        }
        let managed = try factory(socketPath)
        cancelHandle.set(managed.close)
        do {
            return ResultBox(try await startAndSend(managed, method: method, params: params,
                                                    detailed: detailed, limit: limit))
        } catch ProtocolFailure.server(let error) {
            throw error
        } catch ProtocolFailure.framing(let error) {
            managed.close()
            resetLive()
            throw error
        } catch {
            managed.close()
            resetLive()
            throw error
        }
    }

    private func sendOnExisting(_ current: Live, method: String, params: [String: any Sendable],
                                detailed: Bool, limit: Int) async throws -> [String: Any] {
        var state = current
        let id = state.nextID
        state.nextID += 1
        let line = try encodeLine(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        try await state.managed.transport.send(line)
        do {
            let reply = try await receiveReply(to: id, method: method, detailed: detailed, limit: limit,
                                               buffer: &state.buffer, transport: state.managed.transport)
            live = state
            return reply
        } catch ProtocolFailure.server(let error) {
            live = state
            throw ProtocolFailure.server(error)
        }
    }

    private func startAndSend(_ managed: AcpmuxStatusPool.ManagedTransport, method: String,
                              params: [String: any Sendable], detailed: Bool, limit: Int) async throws -> [String: Any] {
        try await managed.transport.start()
        let initialize: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": 1,
                       "clientInfo": ["name": "cmux-next-agent-pane", "version": "1"],
                       "clientCapabilities": [:]],
        ]
        let req: [String: Any] = ["jsonrpc": "2.0", "id": 2, "method": method, "params": params]
        let payload = try encodeLine(initialize) + encodeLine(req)
        try await managed.transport.send(payload)
        var buffer = Data()
        do {
            let reply = try await receiveReply(to: 2, method: method, detailed: detailed, limit: limit,
                                               buffer: &buffer, transport: managed.transport)
            live = Live(managed: managed, nextID: 3, buffer: buffer)
            return reply
        } catch ProtocolFailure.server(let error) {
            live = Live(managed: managed, nextID: 3, buffer: buffer)
            throw ProtocolFailure.server(error)
        }
    }

    private func oneShot(method: String, params: [String: any Sendable], deadline: Duration?,
                         detailed: Bool, limit: Int) async throws -> [String: Any] {
        let managed = try factory(socketPath)
        defer { managed.close() }
        let operation: @Sendable () async throws -> ResultBox = {
            ResultBox(try await AcpmuxStatusClient.exchange(method, params: params, transport: managed.transport,
                                                            detailed: detailed, limit: limit))
        }
        guard let deadline else {
            return try await withTaskCancellationHandler(operation: operation, onCancel: { managed.close() }).value
        }
        return try await withAgentPaneDeadline(deadline, label: "acpmux \(method)",
                                               onTimeout: { managed.close() }, operation).value
    }

    private func resetLive() {
        if let current = live {
            live = nil
            current.managed.close()
        }
    }

    private func scheduleIdleClose() {
        guard live != nil else { return }
        idleTimer.schedule(after: idleTimeout) { [weak self] in
            // task-owner: one-shot idle close fired by DemandTimer; ends immediately.
            Task { await self?.closeIfIdle() }
        }
    }

    private func closeIfIdle() {
        guard !busy else { return }
        resetLive()
    }

    private func encodeLine(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object) + Data([0x0A])
    }

    private func receiveReply(to id: Int, method: String, detailed: Bool, limit: Int, buffer: inout Data,
                              transport: any AcpmuxRPCTransport) async throws -> [String: Any] {
        while true { // wakeup-allow: each pass drains buffered lines or awaits socket data; EOF, error or deadline ends it
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                guard line.count <= limit else {
                    throw ProtocolFailure.framing(AcpmuxStatusClient.Failure.rpc("\(method) reply too large"))
                }
                let frame = Data(line)
                buffer.removeSubrange(buffer.startIndex...newline)
                do {
                    let parsed = detailed ? try AcpmuxStatusClient.detailedReply(to: id, in: frame)
                                          : try AcpmuxStatusClient.reply(to: id, in: frame)
                    if let parsed { return parsed }
                } catch {
                    throw ProtocolFailure.server(error)
                }
            }
            if buffer.count > limit {
                throw ProtocolFailure.framing(AcpmuxStatusClient.Failure.rpc("\(method) reply too large"))
            }
            guard let chunk = try await transport.receive() else { throw AcpmuxStatusClient.Failure.closed }
            buffer += chunk
        }
    }
}

nonisolated extension AcpmuxStatusClient {
    /// Non-stateful host-backed RPC caller closure (keeps value types like ``AcpmuxConnection`` non-stateful).
    typealias StatusCaller = @Sendable (_ method: String, _ params: [String: any Sendable], _ deadline: Duration?) async throws -> ResultBox

    static func call(socketPath: String, method: String, params: [String: any Sendable] = [:],
                     pool: AcpmuxStatusPool?, deadline: Duration?, detailed: Bool = false,
                     limit: Int = 1 << 20) async throws -> [String: Any] {
        if let pool {
            return try await pool.call(socketPath: socketPath, method: method, params: params,
                                       deadline: deadline, detailed: detailed, limit: limit)
        }
        return try await call(socketPath: socketPath, method: method, params: params,
                              deadline: deadline, detailed: detailed, limit: limit)
    }

    static func status(socketPath: String, pool: AcpmuxStatusPool?, deadline: Duration) async throws -> AcpmuxStatus {
        AcpmuxStatus(try await call(socketPath: socketPath, method: "_acpmux/status",
                                    params: ["omitPeers": true], pool: pool, deadline: deadline))
    }

    static func hostStatusCaller(socketPath: String?, pool: AcpmuxStatusPool) -> StatusCaller? {
        guard let socketPath else { return nil }
        return { method, params, deadline in
            ResultBox(try await pool.call(socketPath: socketPath, method: method, params: params, deadline: deadline))
        }
    }

    static func rawStatus(socketPath: String, caller: StatusCaller?, deadline: Duration) async throws -> [String: Any] {
        guard let caller else { return try await call(socketPath: socketPath, method: "_acpmux/status", deadline: deadline) }
        return try await caller("_acpmux/status", [:], deadline).value
    }

    static func rawStatus(socketPath: String, pool: AcpmuxStatusPool?, deadline: Duration) async throws -> [String: Any] {
        try await call(socketPath: socketPath, method: "_acpmux/status", pool: pool, deadline: deadline)
    }

    private static func webModesParams(sessionId: String?, configId: String?, value: String?) -> [String: any Sendable] {
        var params: [String: any Sendable] = [:]
        if let sessionId { params["sessionId"] = sessionId }
        if let configId { params["configId"] = configId }
        if let value { params["value"] = value }
        return params
    }

    private static func parseWebModes(_ result: [String: Any]?) -> AcpmuxWebModes? {
        guard let result, let fields = result["modeFields"] as? [String],
              let free = result["freeConfigIds"] as? [String] else { return nil }
        return AcpmuxWebModes(modeFields: Set(fields), freeConfigIds: Set(free),
                              asks: (result["session"] as? [String: Any])?["asks"] as? Bool)
    }

    static func webModes(socketPath: String, pool: AcpmuxStatusPool,
                         sessionId: String?, configId: String?, value: String?) async -> AcpmuxWebModes? {
        let params = webModesParams(sessionId: sessionId, configId: configId, value: value)
        return parseWebModes(try? await pool.call(socketPath: socketPath, method: "_acpmux/web_modes",
                                                  params: params, deadline: AcpmuxEnvironment.answerDeadline))
    }

    static func webModesReader(
        socketPath: @escaping @MainActor () -> String?,
        hostReader: @escaping @MainActor () -> (@Sendable (String?, String?, String?) async -> AcpmuxWebModes?)? = { nil }
    ) -> @MainActor (_ sessionId: String?, _ configId: String?, _ value: String?) async -> AcpmuxWebModes? {
        let fallback = AcpmuxStatusPool()
        return { sessionId, configId, value in
            if let reader = hostReader() { return await reader(sessionId, configId, value) }
            guard let path = socketPath() else { return nil }
            return await webModes(socketPath: path, pool: fallback, sessionId: sessionId, configId: configId, value: value)
        }
    }

    static func webModesReader(
        socketPath: @escaping @MainActor () -> String?, caller: @escaping @MainActor () -> StatusCaller?,
        fallback: AcpmuxStatusPool
    ) -> @MainActor (_ sessionId: String?, _ configId: String?, _ value: String?) async -> AcpmuxWebModes? {
        { sessionId, configId, value in
            if let call = caller() {
                let params = webModesParams(sessionId: sessionId, configId: configId, value: value)
                return parseWebModes((try? await call("_acpmux/web_modes", params, AcpmuxEnvironment.answerDeadline))?.value)
            }
            guard let path = socketPath() else { return nil }
            return await webModes(socketPath: path, pool: fallback, sessionId: sessionId, configId: configId, value: value)
        }
    }

    static func hostWebModesReader(socketPath: String?, pool: AcpmuxStatusPool) -> (@Sendable (String?, String?, String?) async -> AcpmuxWebModes?)? {
        guard let socketPath else { return nil }
        return { await webModes(socketPath: socketPath, pool: pool, sessionId: $0, configId: $1, value: $2) }
    }
}
