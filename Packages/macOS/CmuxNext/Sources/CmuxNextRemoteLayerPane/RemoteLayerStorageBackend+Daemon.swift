public import CmuxNextDaemon
import CmuxRemoteLayerWire
import Foundation

nonisolated extension RemoteLayerStorageBackend {
    /// What helpers save, kept by this Mac's terminal daemon (`helper_storage.*`; cmux-tui-core helper_storage.rs),
    /// which takes these operations from the verified app alone. `link`: the app's connection to it.
    public static func daemon(link: CloudAPIDaemonLink) -> Self {
        @Sendable func send(_ operation: String, _ params: [String: JSONValue], key: String?) async throws(Refusal) -> JSONValue {
            guard let connection = link.connection else { throw .unavailable }
            do {
                return try await ResourceRelayClient(connection: connection).send(operation: operation, params: params, idempotencyKey: key)
            } catch DaemonError.command(_, let message, let code, let details, _) {
                // `operation.failed` names its reason inside: `storage_full`, `value_too_large`, `not_open`.
                guard case .object(let fields)? = details, case .object(let extra)? = fields["extra"], case .string(let reason)? = extra["reason"]
                else { throw Refusal(code: code ?? "storage_failed", message: message) }
                throw Refusal(code: reason, message: message)
            } catch { throw .unavailable }
        }
        return Self(open: { scope async throws(Refusal) in
            let reply = try await send("helper_storage.open", params(scope), key: nil)
            guard case .object(let fields) = reply, case .object(let values)? = fields["values"] else {
                throw Refusal(code: "storage_failed", message: "the daemon's answer is not a storage's")
            }
            let directory: String? = if case .string(let path)? = fields["directory"] { path } else { nil }
            return .init(values: values.mapValues(RemoteLayerJSON.init), directory: directory)
        }, write: { scope, changes async throws(Refusal) in
            var request = params(scope)
            request["changes"] = .object(changes.mapValues(JSONValue.init))
            _ = try await send("helper_storage.write", request, key: UUID().uuidString.lowercased())
        }, delete: { helper async throws(Refusal) in
            _ = try await send("helper_storage.delete", ["helper": .string(helper)], key: UUID().uuidString.lowercased())
        })
    }

    private static func params(_ scope: RemoteLayerStorageScope) -> [String: JSONValue] {
        var params: [String: JSONValue] = ["helper": .string(scope.helper)]
        if let tab = scope.tab { params["tab"] = .string(tab) }
        return params
    }
}

nonisolated extension RemoteLayerJSON {
    init(_ value: JSONValue) {
        self = switch value {
        case .null: .null
        case .bool(let value): .bool(value)
        case .number(let value): .number(value)
        case .string(let value): .string(value)
        case .array(let values): .array(values.map(RemoteLayerJSON.init))
        case .object(let fields): .object(fields.mapValues(RemoteLayerJSON.init))
        }
    }
}

nonisolated extension JSONValue {
    init(_ value: RemoteLayerJSON) {
        self = switch value {
        case .null: .null
        case .bool(let value): .bool(value)
        case .number(let value): .number(value)
        case .string(let value): .string(value)
        case .array(let values): .array(values.map(JSONValue.init))
        case .object(let fields): .object(fields.mapValues(JSONValue.init))
        }
    }
}
