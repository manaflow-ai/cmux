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
                          deadline: Duration?, limit: Int = 1 << 20) async throws -> [String: Any] {
        try await callBox(socketPath: socketPath, method: method, params: params, deadline: deadline, limit: limit).value
    }

    private func callBox(socketPath: String, method: String, params: [String: any Sendable],
                         deadline: Duration?, limit: Int) async throws -> ResultBox {
        let session = session(for: socketPath)
        return try await session.callBox(method: method, params: params, deadline: deadline, limit: limit)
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
        }

        private let state = OSAllocatedUnfairLock(initialState: Box())

        func set(_ close: (@Sendable () -> Void)?) {
            state.withLock { $0.close = close }
        }

        func cancel() {
            let fn = state.withLock { box -> (@Sendable () -> Void)? in
                let copy = box.close
                box.close = nil
                return copy
            }
            fn?()
        }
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
                          limit: Int = 1 << 20) async throws -> [String: Any] {
        try await callBox(method: method, params: params, deadline: deadline, limit: limit).value
    }

    func callBox(method: String, params: [String: any Sendable] = [:], deadline: Duration?,
                 limit: Int = 1 << 20) async throws -> ResultBox {
        // Never block a concurrent caller behind an in-flight read on the shared socket.
        if busy {
            return ResultBox(try await oneShot(method: method, params: params, deadline: deadline, limit: limit))
        }
        busy = true
        idleTimer.cancel()
        defer {
            busy = false
            scheduleIdleClose()
        }
        let cancelHandle = CancelHandle()
        let operation: @Sendable () async throws -> ResultBox = {
            try await self.perform(method: method, params: params, limit: limit, cancelHandle: cancelHandle)
        }
        guard let deadline else {
            return try await withTaskCancellationHandler(operation: operation, onCancel: { cancelHandle.cancel() })
        }
        return try await withAgentPaneDeadline(deadline, label: "acpmux \(method)",
                                               onTimeout: { cancelHandle.cancel() }, operation)
    }

    private func perform(method: String, params: [String: any Sendable], limit: Int,
                         cancelHandle: CancelHandle) async throws -> ResultBox {
        defer { cancelHandle.set(nil) }
        // Try the existing initialized socket once; on transport error (daemon restarted or idle
        // close), transparently reconnect and initialize once.
        if let existing = live {
            cancelHandle.set(existing.managed.close)
            do {
                return ResultBox(try await sendOnExisting(existing, method: method, params: params, limit: limit))
            } catch {
                resetLive()
                if Task.isCancelled { throw error }
            }
        }
        let managed = try factory(socketPath)
        cancelHandle.set(managed.close)
        do {
            return ResultBox(try await startAndSend(managed, method: method, params: params, limit: limit))
        } catch {
            managed.close()
            resetLive()
            throw error
        }
    }

    private func sendOnExisting(_ current: Live, method: String, params: [String: any Sendable],
                                limit: Int) async throws -> [String: Any] {
        var state = current
        let id = state.nextID
        state.nextID += 1
        let line = try encodeLine(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        try await state.managed.transport.send(line)
        let reply = try await receiveReply(to: id, method: method, limit: limit, buffer: &state.buffer,
                                           transport: state.managed.transport)
        live = state
        return reply
    }

    private func startAndSend(_ managed: AcpmuxStatusPool.ManagedTransport, method: String,
                              params: [String: any Sendable], limit: Int) async throws -> [String: Any] {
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
        let reply = try await receiveReply(to: 2, method: method, limit: limit, buffer: &buffer,
                                           transport: managed.transport)
        live = Live(managed: managed, nextID: 3, buffer: buffer)
        return reply
    }

    private func oneShot(method: String, params: [String: any Sendable], deadline: Duration?,
                         limit: Int) async throws -> [String: Any] {
        let managed = try factory(socketPath)
        defer { managed.close() }
        let operation: @Sendable () async throws -> ResultBox = {
            ResultBox(try await AcpmuxStatusClient.exchange(method, params: params,
                                                            transport: managed.transport, limit: limit))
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

    private func receiveReply(to id: Int, method: String, limit: Int, buffer: inout Data,
                              transport: any AcpmuxRPCTransport) async throws -> [String: Any] {
        while true { // wakeup-allow: each pass drains buffered lines or awaits socket data; EOF, error or deadline ends it
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                guard line.count <= limit else { throw AcpmuxStatusClient.Failure.rpc("\(method) reply too large") }
                let frame = Data(line)
                buffer.removeSubrange(buffer.startIndex...newline)
                if let parsed = try AcpmuxStatusClient.reply(to: id, in: frame) {
                    return parsed
                }
            }
            if buffer.count > limit { throw AcpmuxStatusClient.Failure.rpc("\(method) reply too large") }
            guard let chunk = try await transport.receive() else { throw AcpmuxStatusClient.Failure.closed }
            buffer += chunk
        }
    }
}

nonisolated extension AcpmuxStatusClient {
    /// `_acpmux/status` (`omitPeers: true`) over `pool` when present, else one-shot ``status(socketPath:deadline:)``.
    static func status(socketPath: String, pool: AcpmuxStatusPool?, deadline: Duration) async throws -> AcpmuxStatus {
        guard let pool else { return try await status(socketPath: socketPath, deadline: deadline) }
        return AcpmuxStatus(try await pool.call(socketPath: socketPath, method: "_acpmux/status",
                                                params: ["omitPeers": true], deadline: deadline))
    }

    /// Builds a `_acpmux/web_modes` reader backed by an owned ``AcpmuxStatusPool`` so repeated
    /// mode queries on a transport reuse one initialized Unix socket without any global singleton.
    static func webModes(socketPath: String, pool: AcpmuxStatusPool,
                         sessionId: String?, configId: String?, value: String?) async -> AcpmuxWebModes? {
        var params: [String: any Sendable] = [:]
        if let sessionId { params["sessionId"] = sessionId }
        if let configId { params["configId"] = configId }
        if let value { params["value"] = value }
        guard let result = try? await pool.call(socketPath: socketPath, method: "_acpmux/web_modes",
                                                params: params, deadline: AcpmuxEnvironment.answerDeadline),
              let fields = result["modeFields"] as? [String],
              let free = result["freeConfigIds"] as? [String] else { return nil }
        return AcpmuxWebModes(modeFields: Set(fields), freeConfigIds: Set(free),
                              asks: (result["session"] as? [String: Any])?["asks"] as? Bool)
    }

    static func webModesReader(
        socketPath: @escaping @MainActor () -> String?,
        hostReader: @escaping @MainActor () -> (@Sendable (String?, String?, String?) async -> AcpmuxWebModes?)? = { nil }
    ) -> @MainActor (_ sessionId: String?, _ configId: String?, _ value: String?) async -> AcpmuxWebModes? {
        let fallback = AcpmuxStatusPool()
        return { sessionId, configId, value in
            if let reader = hostReader() {
                return await reader(sessionId, configId, value)
            }
            guard let path = socketPath() else { return nil }
            return await webModes(socketPath: path, pool: fallback, sessionId: sessionId, configId: configId, value: value)
        }
    }

    static func hostWebModesReader(socketPath: String?, pool: AcpmuxStatusPool) -> (@Sendable (String?, String?, String?) async -> AcpmuxWebModes?)? {
        guard let socketPath else { return nil }
        return { sessionId, configId, value in
            await webModes(socketPath: socketPath, pool: pool, sessionId: sessionId, configId: configId, value: value)
        }
    }
}
