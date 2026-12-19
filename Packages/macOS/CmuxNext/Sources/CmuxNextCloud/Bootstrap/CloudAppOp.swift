public import CmuxNextDaemon
public import Foundation

/// Cloud ops through the Cloud app server (`cmux/cloud`, contract 2.1):
/// `apps-run` on the local daemon; the server checks the args and origin,
/// keeps the machine projection, and reaches the cmux-next API Worker
/// through the host credential relay (install token, `CloudCredentialProvider`).
/// Never `/api/vm`.
/// A `LocalizedError`: a create's failure (the environment ensure) reads as this sentence, not "Something went wrong."
public nonisolated struct CloudAppOpFailure: LocalizedError, Equatable, Sendable, CustomStringConvertible {
    /// The server's code (`cmux.cloud.<reason>`).
    public var code: String
    public var message: String
    public var details: JSONValue?
    /// The server's `retryable`: the same op may answer when asked again (a backend blip,
    /// `owner.unreachable`, a busy relay). Reads use it to ask again quietly.
    public var retryable: Bool

    public static let approvalPending = "cmux.cloud.approval_pending"
    /// The op needs a paid plan (`cloud.plan.required`).
    public static let planRequired = "cmux.cloud.plan_required"

    public init(code: String, message: String, details: JSONValue? = nil, retryable: Bool = false) {
        self.code = code
        self.message = message
        self.details = details
        self.retryable = retryable
    }

    /// The approval request id (`apr_…`) of an approval code.
    public var approvalRequest: String? { details?["request"]?.stringValue }
    /// `code: message` of a pending answer's `details.last_run_error`: the backend's refusal of the approved
    /// run that sent it back to pending (cmux-platform#2180), or nil when it has none.
    public var lastRunError: String? {
        guard let last = details?["last_run_error"] else { return nil }
        let code = last["code"]?.stringValue ?? "", message = last["message"]?.stringValue ?? ""
        let text = code.isEmpty || message.isEmpty || message == code ? (message.isEmpty ? code : message) : "\(code): \(message)"
        return text.isEmpty ? nil : text
    }

    public var description: String { message.isEmpty ? code : message }
    public var errorDescription: String? { description }

    /// The failure for the log: its code, its message and its details, so a daemon refusal such as
    /// `apps.unknown` names itself and what the daemon's catalog held (``description`` is the person's text).
    public var logDescription: String {
        var text = code.isEmpty ? message : "\(code): \(message)"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if let details, let data = try? encoder.encode(details), let json = String(data: data, encoding: .utf8) {
            text += " details=\(json)"
        }
        return text
    }

    /// ``logDescription`` of a ``CloudAppOpFailure``, else the error as it describes itself.
    public static func logText(_ error: any Error) -> String {
        (error as? CloudAppOpFailure)?.logDescription ?? String(describing: error)
    }
}

public extension JSONValue {
    /// The id of an app op's answer's `record` (`{"snapshot": {"id"}}`, `{"machine": {"id"}}`); nil when
    /// `record` is nil. An answer with no such id is `cmux.cloud.bad_response`.
    func recordID(_ record: String?, op: String) throws -> String? {
        guard let record else { return nil }
        guard let id = self[record]?["id"]?.stringValue, !id.isEmpty else {
            throw CloudAppOpFailure(code: "cmux.cloud.bad_response", message: "\(op) answered no \(record)")
        }
        return id
    }
}

/// One Cloud app op: `op`, JSON `args`, an idempotency key for a mutation
/// (nil for a read), and the wire origin.
public typealias CloudAppOp = @Sendable (_ op: String, _ args: JSONValue, _ key: String?, _ origin: AppsRunRequest.Origin) async throws -> JSONValue

/// Reads the account-scoped Cloud v2 machine projection, including every page.
/// A repeated or unbounded cursor is rejected so callers never present a partial inventory.
public struct CloudMachineListReader: Sendable {
    public var appOp: CloudAppOp

    public init(appOp: @escaping CloudAppOp) { self.appOp = appOp }

    public func read() async throws -> [CloudMachine] {
        var records: [CloudMachine] = []
        var cursor: String?
        var seenCursors = Set<String>()
        for _ in 0..<100 {
            var args: [String: JSONValue] = ["limit": .number(100)]
            if let cursor { args["cursor"] = .string(cursor) }
            let page = try await appOp("cloud.machine.list", .object(args), nil, .script)
            guard let rows = page["machines"]?.arrayValue else {
                throw CloudAppOpFailure(code: "cmux.cloud.bad_response", message: "Cloud machine list returned no machines")
            }
            for row in rows {
                guard let machine = CloudMachine(next: row) else {
                    throw CloudAppOpFailure(code: "cmux.cloud.bad_response", message: "Cloud machine list returned an invalid machine")
                }
                records.append(machine)
            }
            guard let next = page["next_cursor"]?.stringValue, !next.isEmpty else { return records }
            guard seenCursors.insert(next).inserted else {
                throw CloudAppOpFailure(code: "cmux.cloud.bad_response", message: "Cloud machine list repeated its page cursor")
            }
            cursor = next
        }
        throw CloudAppOpFailure(code: "cmux.cloud.bad_response", message: "Cloud machine list exceeded its page limit")
    }
}
