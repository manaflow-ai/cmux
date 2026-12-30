import CryptoKit
import CmuxNextCompat
public import Foundation

/// One `cmux.protocol/2` operation named at runtime, for relays that forward a caller's typed
/// op unchanged (the React pages' bridge: `cmux.history.entries.list` -> `history.entries.list`;
/// plans/cmux-next/react-pages.md 1.1). The daemon validates params against its catalog; the
/// relay never interprets them. Its own type, not a `DaemonConnection` member (that type's line
/// budget is frozen).
public struct ResourceRelayClient: Sendable {
    public let connection: DaemonConnection

    public init(connection: DaemonConnection) {
        self.connection = connection
    }

    /// Sends `operation` with `params` and returns its raw `result`. Mutations need
    /// `idempotencyKey`; refusals arrive as `DaemonError.command` with the daemon's code.
    public func send(operation: String, params: [String: JSONValue], idempotencyKey: String?,
                     origin: JSONValue? = nil) async throws -> JSONValue {
        try await connection.resourceRequest({ id in
            ResourceRequestEnvelope(id: id, operation: operation, params: params, idempotencyKey: idempotencyKey, origin: origin)
        }, as: JSONValue.self)
    }

    /// Sends `operation` with UTF-8 JSON `paramsData` and returns the raw JSON `result` bytes,
    /// mapping `DaemonError.command` owner codes (`details.extra.code`) through `mapOwnerError`.
    public static func sendJSON(connection: DaemonConnection?, operation: String, paramsData: Data, idempotencyKey: String?,
                                mapOwnerError: @Sendable (_ code: String, _ message: String) -> (any Error)? = { _, _ in nil }) async throws -> Data {
        guard let connection else { throw DaemonError.notConnected }
        let params = try JSONCoders.decode([String: JSONValue].self, from: paramsData)
        do {
            let result = try await ResourceRelayClient(connection: connection).send(operation: operation, params: params, idempotencyKey: idempotencyKey)
            return try JSONCoders.encode(result)
        } catch let error as DaemonError {
            if case .command(_, let message, _, let details, _) = error,
               let code = details?["extra"]?["code"]?.stringValue,
               let mapped = mapOwnerError(code, message) {
                throw mapped
            }
            throw error
        }
    }

    /// The daemon capability that accepts the `origin` envelope field and
    /// `origin.confirmation.issue` (page calls narrowed to `page`, raised to `user` only with a
    /// native-sheet confirmation token).
    public static let originClaimCapability = "origin-claim-v1"

    /// Compatibility for session-scoped requests. Callers that know the operation should
    /// use `paramsDigest(_:operation:)` so machine catalog reads omit session defaults.
    public static func paramsDigest(_ params: [String: JSONValue]) throws -> String {
        try paramsDigest(params, operation: "")
    }

    /// SHA-256 (hex) of this operation's `params` exactly as sent, canonical JSON: sorted
    /// keys, no whitespace, UTF-8. A confirmation token is bound to it.
    public static func paramsDigest(_ params: [String: JSONValue], operation: String) throws -> String {
        let data = try JSONCoders.encodeSortedWithoutEscapingSlashes(ResourceRequestEnvelope.wireParams(params, operation: operation))
        return HexEncoding.lowercase(SHA256.hash(data: data))
    }
}
