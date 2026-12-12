import CmuxEgress
import Foundation
import Network

nonisolated extension AcpmuxStatusClient {
    /// `method` to the daemon on `socketPath`: a request on its held line (``AcpmuxHeldLine``, one
    /// connection and one `initialize` for all calls), or `initialize` and `method` on a connection
    /// of its own when the line is full or the method ends the daemon. `detailed` replies
    /// with ``AcpmuxRPCError`` (the JSON-RPC code and data) instead of `.rpc(message)`.
    /// With `requiredFeature`, no operation is sent before that connection advertises it.
    /// `deadline` nil: the call ends at the answer, at the daemon's close of the connection (a
    /// daemon that exited) or at the caller's cancel; no timer decides it.
    static func call(socketPath: String, method: String, params: [String: any Sendable] = [:],
                     deadline: Duration?, detailed: Bool = false, limit: Int = 1 << 20,
                     requiredFeature: String? = nil, requiredCapability: String? = nil) async throws -> [String: Any] {
        if AcpmuxHeldLine.carries(method: method, limit: limit) {
            let line = AcpmuxHeldLine.line(socketPath: socketPath)
            if let id = await line.reserve() {
                return try await held(line, id: id, method: method, params: params, deadline: deadline, detailed: detailed,
                                      limit: limit, requiredFeature: requiredFeature, requiredCapability: requiredCapability)
            }
        }
        // The daemon stops or swaps (or may have, when the call failed): the held line's next call
        // connects to whatever answers next.
        let resets = AcpmuxHeldLine.oneShotMethods.contains(method)
        do {
            let result = try await oneShot(socketPath: socketPath, method: method, params: params, deadline: deadline,
                                           detailed: detailed, limit: limit, requiredFeature: requiredFeature,
                                           requiredCapability: requiredCapability)
            if resets { await AcpmuxHeldLine.line(socketPath: socketPath).reset() }
            return result
        } catch {
            if resets { await AcpmuxHeldLine.line(socketPath: socketPath).reset() }
            throw error
        }
    }

    /// `initialize`, then `method`, on a connection of its own, closed after.
    static func oneShot(socketPath: String, method: String, params: [String: any Sendable] = [:],
                        deadline: Duration?, detailed: Bool = false, limit: Int = 1 << 20,
                        requiredFeature: String? = nil, requiredCapability: String? = nil) async throws -> [String: Any] {
        let connection = CmuxEgress.connection(to: try unixEndpoint(socketPath), using: .tcp, site: "CmuxNextAgentPane.AcpmuxStatusClient")
        defer { connection.cancel() }
        let operation: @Sendable () async throws -> ResultBox = {
            ResultBox(try await exchange(method, params: params, transport: AcpmuxSocketTransport(connection: connection),
                                         detailed: detailed, limit: limit, requiredFeature: requiredFeature,
                                         requiredCapability: requiredCapability))
        }
        guard let deadline else {
            // A cancelled connection fails its pending start, send and receive.
            return try await withTaskCancellationHandler(operation: operation, onCancel: { connection.cancel() }).value
        }
        let box = try await withAgentPaneDeadline(deadline, label: "acpmux \(method)", onTimeout: { connection.cancel() }, operation)
        return box.value
    }

    /// `call` as request `id` on the socket's held line (``AcpmuxHeldLine``): no connection and no
    /// `initialize` of its own.
    static func held(_ line: AcpmuxHeldLine, id: Int, method: String, params: [String: any Sendable],
                     deadline: Duration?, detailed: Bool, limit: Int,
                     requiredFeature: String?, requiredCapability: String?) async throws -> [String: Any] {
        let operation: @Sendable () async throws -> ResultBox = {
            let frame = try await line.request(id: id, method: method, params: params,
                                               requiredFeature: requiredFeature, requiredCapability: requiredCapability)
            guard frame.count <= limit else { throw Failure.rpc("\(method) reply too large") }
            guard let parsed = detailed ? try detailedReply(to: id, in: frame) : try reply(to: id, in: frame) else { throw Failure.closed }
            return ResultBox(parsed)
        }
        let abandon: @Sendable () -> Void = {
            // task-owner: one hop to the line's actor; it answers the call and returns
            Task { await line.abandon(id: id) }
        }
        guard let deadline else {
            return try await withTaskCancellationHandler(operation: operation, onCancel: abandon).value
        }
        return try await withAgentPaneDeadline(deadline, label: "acpmux \(method)", onTimeout: abandon, operation).value
    }
}
