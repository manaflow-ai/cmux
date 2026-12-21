public import Foundation
import CmuxNextCompat

/// The app's own local daemon connection, for the Cloud API calls (`cloud.<call>`, capability `cloud-api-v1`) the app
/// used to send through a `cmux cloud api` child each. The app sets it when its local daemon connects and clears it
/// when that connection goes; read from any thread.
public nonisolated final class CloudAPIDaemonLink: Sendable {
    private let state = Mutex<DaemonConnection?>(nil)
    public init() {}
    public var connection: DaemonConnection? { state.withLock { $0 } }
    public func set(_ connection: DaemonConnection?) { state.withLock { $0 = connection } }
}

/// One `cmux cloud api` call (cmux-tui `cli/cloud_api.rs`) sent on a connection the app already holds, so no child
/// process starts and no temp file is made for it. It takes the child's stdin bytes (the request JSON, then `\n` and
/// a keyed start's key) and answers the child's stdout line (`{"ok":true,"body":B}` or `{"ok":false,"error":E}`),
/// built as `call_socket` builds it: the same operation, params, idempotency key and failure mapping.
public struct CloudAPISocketCall {
    public init() {}
    /// What became of a call.
    public enum Outcome: Sendable {
        /// The answer line, as the child prints it.
        case answer(Data)
        /// Nothing was sent (no connection, or a daemon without `cloud-api-v1`): the caller may send it another way.
        case notSent
        /// Sent, then no answer (the connection closed, or the deadline passed): the call may have run.
        case noAnswer
    }

    /// The `cloud.*` operations of resource-operations-v2.json whose `class` is `read`; every other is a mutation,
    /// which takes an idempotency key and answers its body in `value` (`ResourceOperation::is_mutation`).
    public static let reads: Set<String> = [
        "artifacts.read", "machine.chat_access", "owner.github_app", "owner.github_list", "owner.github_repos",
        "owner.handoff_wait", "owner.handoffs", "owner.harness_login_copy", "owner.turns", "runs.wait", "vm.domains",
        "vm.firewall_get", "vm.firewall_list", "vm.networks", "vm.publication_api_keys", "vm.publications",
    ]

    /// The request object and the bytes after its line (a keyed start's key), as the child reads its stdin.
    static func split(_ input: Data) -> (request: [String: JSONValue], tail: Data)? {
        let parts = input.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: false)
        let line = parts.first ?? Data()
        let tail = parts.dropFirst().first ?? Data()
        guard case .object(let request)? = try? JSONDecoder().decode(JSONValue.self, from: line) else { return nil }
        return (request, Data(tail))
    }

    /// The operation's params, as `cli/cloud_api.rs` `params` makes them from the request's fields.
    static func params(_ request: [String: JSONValue], key: Data) -> [String: JSONValue] {
        var params: [String: JSONValue] = [
            "machine": .string("current"), "session": .string("current"),
            "api": request["api"] ?? .string(""), "auth": request["auth"] ?? .string("stack"),
            "access_token": request["credential"] ?? .string(""),
            "local_only": request["local_only"] ?? .bool(false),
            "args": request["args"] ?? .object([:]),
        ]
        for (name, field) in [("refresh_token", "refresh"), ("team", "team"), ("app_version", "app_version"), ("cloud_backend", "cloud_backend")] {
            if let value = request[field], value != .null { params[name] = value }
        }
        if !key.isEmpty { params["key_base64"] = .string(key.base64EncodedString()) }
        return params
    }

    /// The child's failure object for a daemon refusal: the library's own (`details.extra.failure`) when the daemon
    /// ran the call, else a transport failure with the refusal's message (`cli/cloud_api.rs` `from_error`).
    static func failure(message: String, details: JSONValue?) -> JSONValue {
        if case .object(let details)? = details, case .object(let extra)? = details["extra"],
           case .object(let failure)? = extra["failure"], case .string(let kind)? = failure["kind"],
           ["timed_out", "transport", "no_backend", "http", "plan_required", "decoding"].contains(kind) {
            return .object(failure)
        }
        return .object(["kind": .string("transport"), "message": .string(message)])
    }

    static func line(_ answer: JSONValue) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return ((try? encoder.encode(answer)) ?? Data(#"{"ok":false,"error":{"kind":"decoding","message":"unencodable answer"}}"#.utf8)) + Data([0x0A])
    }

    /// Sends the call `input` names on `connection` and answers as the child would.
    public static func send(_ input: Data, on connection: DaemonConnection, timeout: Duration) async throws -> Outcome {
        guard let (request, key) = split(input), case .string(let call)? = request["call"], !call.isEmpty else {
            return .answer(line(.object(["ok": .bool(false), "error": .object(["kind": .string("transport"),
                                                                              "message": .string("the request could not be read")])])))
        }
        let operation = "cloud." + call, mutation = !reads.contains(call)
        let sent = params(request, key: key)
        let idempotencyKey = mutation ? UUID().uuidString : nil
        do {
            let result = try await connection.resourceRequest({ id in
                ResourceRequestEnvelope(id: id, operation: operation, params: sent, idempotencyKey: idempotencyKey)
            }, as: JSONValue.self, timeout: timeout, requiring: "cloud-api-v1")
            var body = result
            var diagnostics: JSONValue?
            if mutation {
                if case .object(let fields) = result {
                    body = fields["value"] ?? .null
                    diagnostics = fields["cloud_backend_diagnostics"]
                } else {
                    body = .null
                }
            } else if case .object(let fields) = result,
                      fields["__cmux_cloud_api_envelope"] == .bool(true) {
                body = fields["value"] ?? .null
                diagnostics = fields["cloud_backend_diagnostics"]
            }
            var answer: [String: JSONValue] = ["ok": .bool(true), "body": body]
            if let diagnostics, diagnostics != .null { answer["cloud_backend_diagnostics"] = diagnostics }
            return .answer(line(.object(answer)))
        } catch DaemonError.notConnected, DaemonError.missingCapabilities {
            return .notSent
        } catch DaemonError.command(_, let message, _, let details, _) {
            var answer: [String: JSONValue] = ["ok": .bool(false), "error": failure(message: message, details: details)]
            if case .object(let d)? = details, case .object(let extra)? = d["extra"],
               let diagnostics = extra["cloud_backend_diagnostics"], diagnostics != .null {
                answer["cloud_backend_diagnostics"] = diagnostics
            }
            return .answer(line(.object(answer)))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .noAnswer
        }
    }
}
