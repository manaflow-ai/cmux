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

    /// Attaches `X-Cmux-Cloud-Backend` to a `URLRequest` only in Debug non-production builds when an
    /// explicit backend selection is active. Release and production-auth builds strip any existing
    /// override header and fail closed to `nil`.
    @discardableResult
    public static func applyCloudBackendHeader(
        to request: inout URLRequest,
        selection: CloudBackendSelection?,
        isDebugBuild: Bool,
        isProductionAuth: Bool
    ) -> CloudBackendSelection? {
        guard isDebugBuild, !isProductionAuth else {
            request.setValue(nil, forHTTPHeaderField: CloudBackendSelection.requestHeader)
            return nil
        }
        if request.value(forHTTPHeaderField: CloudBackendSelection.requestHeader) == nil,
           let selection {
            request.setValue(selection.rawValue, forHTTPHeaderField: CloudBackendSelection.requestHeader)
        }
        return CloudBackendSelection.parse(
            request.value(forHTTPHeaderField: CloudBackendSelection.requestHeader)
        )
    }

    /// Route isolation key for shared reads, caches, and cooldown tracking so switching between
    /// `.v3`, `.v1`, and default (or between a local bridge URL and the default API origin) never
    /// bleeds cached responses or 429 cooldowns across backends.
    public static func cacheRouteKey(
        baseURL: URL,
        backend: CloudBackendSelection?,
        isDebugBuild: Bool,
        isProductionAuth: Bool
    ) -> String {
        let normalizedURL = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard isDebugBuild, !isProductionAuth, let backend else {
            return "\(normalizedURL)|default"
        }
        return "\(normalizedURL)|\(backend.rawValue)"
    }

    /// Strips `selection` unconditionally in Release builds (`#if !DEBUG`).
    static func debugCloudBackend(_ selection: CloudBackendSelection?) -> CloudBackendSelection? {
        #if DEBUG
        return selection
        #else
        return nil
        #endif
    }

    /// Extracts server-reported `cloud_backend_diagnostics` synchronously into `Sendable` values
    /// before crossing the `CloudBackendDiagnosticState` actor boundary.
    static func parseCloudBackendDiagnostics(
        from object: [String: Any]
    ) -> (resolved: String, reason: String?, statusCode: Int)? {
        guard let diagnostics = object["cloud_backend_diagnostics"] as? [String: Any],
              let resolved = diagnostics["resolved_backend"] as? String else {
            return nil
        }
        let reason = diagnostics["cohort_reason"] as? String
        let statusCode = (diagnostics["status_code"] as? Int) ?? 200
        return (resolved, reason, statusCode)
    }

    /// Records a parsed server-reported diagnostic tuple into `cloudBackendDiagnostics`.
    func recordCloudBackendDiagnostics(
        _ parsed: (resolved: String, reason: String?, statusCode: Int)?,
        call: String
    ) async {
        guard let parsed else { return }
        await cloudBackendDiagnostics.record(
            resolvedBackend: parsed.resolved,
            cohortReason: parsed.reason,
            requestedBackend: cloudBackend,
            route: "cloud.\(call)",
            statusCode: parsed.statusCode
        )
    }
}
