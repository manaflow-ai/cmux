public import Foundation

/// A typed `/api/vm` failure. `message` is the server's display-safe text
/// (`ui.message` / `message`) when it sent one, `action` its next step
/// ("Run `…`") and `traceId` the support reference a person pastes.
public enum CloudAPIError: Error, Sendable, Equatable, Codable, CustomStringConvertible {
    case notSignedIn
    /// The build points at a loopback origin with no server (local backend mode).
    case noBackend(URL)
    case timedOut(String)
    case transport(String)
    case http(status: Int, code: String?, message: String?, action: String? = nil, traceId: String? = nil)
    /// A refusal a paid plan lifts (`upgradeRequired`, not a credits purchase):
    /// `plan` is the plan that lifts it, `pro` (a free account's create, the free
    /// access window, a Go plan's limits) or `max` (a Pro plan's compute budget,
    /// pool or locked size). `message` is the server's localized text;
    /// `upgradeURL` its cmux.com checkout or pricing link.
    case planRequired(message: String?, upgradeURL: URL?, plan: String = "pro")
    case decoding(String)

    public var description: String { text() }

    /// The text a person reads. An HTTP failure reads as the server's
    /// message, then its next step, then the trace id as `trace` writes it
    /// (the app passes its localized "(trace %@)"). Worded by cmux-cloud-machine `error.rs`.
    public func text(trace: (String) -> String = { "(trace \($0))" }) -> String {
        words(trace: trace("%@"))?.text ?? "unexpected response"
    }

    /// A stable code for a caller that maps failures to its own text: the server's error code
    /// (`run_sandbox_unavailable`, …) when it sent one. Server text: a caller that hands it on
    /// past the app keeps only the codes it knows.
    public var code: String { words(trace: "(trace %@)")?.code ?? "bad_response" }

    /// The system's own text a capturing caller (the CLI, MCP, a probe) reads after the person's sentence, for a failure
    /// that sent no cause of its own (`transport`: DNS, a refused connection, the bundled `cmux` never answering). A person
    /// never reads it. Before, every "Couldn't reach cmux Cloud" a probe's exec or file call answered hid it (prod runs
    /// 46433528388, 46709010919: 95 reads over 300 s, the cause in no row).
    public var callerCause: String? {
        if case let .transport(detail) = self, !detail.isEmpty { return detail }
        return nil
    }

    /// The machine's exec or file route refused because the machine does not run (`vm_not_running`, the Cloud API's
    /// `MachineGuest` refusal): it is paused, pausing or still starting, and a start or resume lets the call go again.
    public var isMachineNotRunning: Bool {
        if case .http(_, let code?, _, _, _) = self { return code == "vm_not_running" }
        return false
    }

    private struct Words: Decodable { var text: String, code: String }

    private func words(trace: String) -> Words? {
        struct Request: Encodable { var error: CloudAPIError, traceFormat: String }
        return CloudMachineRules().call("cloud_model_api_error_text", Request(error: self, traceFormat: trace), as: Words.self)
    }

    /// Parses the standard VM error body (`web/services/vms/routeHelpers.ts`
    /// `vmErrorResponse`: `{error, message, action, traceId, ui:{message, traceId}}`);
    /// a refusal a paid plan lifts is ``planRequired(message:upgradeURL:plan:)``. Read by
    /// cmux-cloud-machine `error::from_response` (op `cloud_model_api_error`).
    static func from(status: Int, data: Data, headerCode: String?) -> CloudAPIError {
        struct Request: Encodable { var status: Int, body: String, headerCode: String? }
        struct Reply: Decodable { var error: CloudAPIError }
        let request = Request(status: status, body: String(decoding: data, as: UTF8.self), headerCode: headerCode)
        return CloudMachineRules().call("cloud_model_api_error", request, as: Reply.self)?.error
            ?? .http(status: status, code: headerCode, message: nil)
    }
}

extension CloudDaemon {
    /// `cmux_cloud_api`'s `Failure` JSON (`kind` and its fields) as the ``CloudAPIError`` case it names.
    static func daemonFailure(_ error: [String: Any], call: String, baseURL: URL) -> CloudAPIError {
        func text(_ name: String) -> String? { (error[name] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        switch text("kind") {
        case "timed_out": return .timedOut(text("path") ?? "cloud.\(call)")
        case "transport": return .transport(text("message") ?? "cmux did not answer cloud.\(call)")
        case "no_backend": return .noBackend(baseURL)
        case "http":
            guard let status = error["status"] as? Int else { return .decoding("cloud.\(call): no status") }
            return .http(status: status, code: text("code"), message: text("message"), action: text("action"), traceId: text("trace_id"))
        case "plan_required":
            return .planRequired(message: text("message"), upgradeURL: text("upgrade_url").flatMap { URL(string: $0) }, plan: text("plan") ?? "pro")
        case "decoding": return .decoding(text("message") ?? "cloud.\(call)")
        default: return .decoding("cloud.\(call): unreadable failure")
        }
    }
}
