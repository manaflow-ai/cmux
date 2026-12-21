public import Foundation

/// Explicit Cloud VM backend cohort selection for Debug development builds.
///
/// Shipping Release builds and production-auth builds never attach
/// `X-Cmux-Cloud-Backend` and always rely on the server's default cohort routing.
public enum CloudBackendSelection: String, Sendable, Equatable {
    case v1
    case v3

    /// Request header sent by Debug non-production builds when an explicit backend override is active.
    public static let requestHeader = "X-Cmux-Cloud-Backend"

    /// Diagnostic response header naming the backend that served the request.
    public static let resolvedResponseHeader = "X-Cmux-Resolved-Cloud-Backend"

    /// Optional diagnostic response header explaining why the cohort router picked that backend.
    public static let cohortReasonResponseHeader = "X-Cmux-Cloud-Cohort-Reason"

    /// Debug-only environment variable selecting the Cloud VM backend cohort (`"v1"` or `"v3"`).
    public static let backendEnvVar = "CMUX_CLOUD_BACKEND"

    /// Debug-only environment variable overriding the Cloud VM client base URL (for example a local
    /// Cloud v3 bridge at `http://127.0.0.1:7338`). Scoped exclusively to the Cloud VM client.
    public static let vmBridgeBaseURLEnvVar = "CMUX_CLOUD_VM_BRIDGE_BASE_URL"

    /// Parses a raw environment or header token (`"v1"` or `"v3"`, case-insensitive).
    /// Empty or unrecognized tokens fail closed to `nil`.
    public static func parse(_ raw: String?) -> CloudBackendSelection? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return CloudBackendSelection(rawValue: trimmed.lowercased())
    }
}

/// Snapshot of the most recent server-reported Cloud backend resolution.
public struct CloudBackendDiagnosticSnapshot: Sendable, Equatable {
    public let resolvedBackend: CloudBackendSelection
    public let cohortReason: String?
    public let requestedBackend: CloudBackendSelection?
    public let observedAt: Date
    public let route: String
    public let statusCode: Int

    public init(
        resolvedBackend: CloudBackendSelection,
        cohortReason: String? = nil,
        requestedBackend: CloudBackendSelection? = nil,
        observedAt: Date = Date(),
        route: String = "",
        statusCode: Int = 200
    ) {
        self.resolvedBackend = resolvedBackend
        self.cohortReason = cohortReason
        self.requestedBackend = requestedBackend
        self.observedAt = observedAt
        self.route = route
        self.statusCode = statusCode
    }
}

/// Actor-isolated diagnostic store recording the latest server-reported Cloud backend
/// (`X-Cmux-Resolved-Cloud-Backend` and optional `X-Cmux-Cloud-Cohort-Reason`) so dev
/// logs and tests can verify which backend actually served recent Cloud VM requests.
public actor CloudBackendDiagnosticState {
    public private(set) var latest: CloudBackendDiagnosticSnapshot?

    public init() {}

    public var resolvedBackend: CloudBackendSelection? { latest?.resolvedBackend }
    public var cohortReason: String? { latest?.cohortReason }

    /// Records a backend resolution from an `HTTPURLResponse`.
    /// Leaves prior state untouched and returns `nil` when the header is missing or unrecognized.
    @discardableResult
    public func record(
        from response: HTTPURLResponse,
        requestedBackend: CloudBackendSelection? = nil,
        route: String = "",
        observedAt: Date = Date()
    ) -> CloudBackendDiagnosticSnapshot? {
        record(
            resolvedBackend: response.value(forHTTPHeaderField: CloudBackendSelection.resolvedResponseHeader),
            cohortReason: response.value(forHTTPHeaderField: CloudBackendSelection.cohortReasonResponseHeader),
            requestedBackend: requestedBackend,
            route: route,
            statusCode: response.statusCode,
            observedAt: observedAt
        )
    }

    /// Records a backend resolution reported by `cmux cloud api` or an HTTP response.
    /// Leaves prior state untouched and returns `nil` when `rawBackend` is missing or unrecognized.
    @discardableResult
    public func record(
        resolvedBackend rawBackend: String?,
        cohortReason rawReason: String? = nil,
        requestedBackend: CloudBackendSelection? = nil,
        route: String = "",
        statusCode: Int = 200,
        observedAt: Date = Date()
    ) -> CloudBackendDiagnosticSnapshot? {
        guard let resolved = CloudBackendSelection.parse(rawBackend) else { return nil }
        let trimmedReason = rawReason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = trimmedReason?.isEmpty == false ? trimmedReason : nil
        let snapshot = CloudBackendDiagnosticSnapshot(
            resolvedBackend: resolved,
            cohortReason: reason,
            requestedBackend: requestedBackend,
            observedAt: observedAt,
            route: route,
            statusCode: statusCode
        )
        latest = snapshot
        return snapshot
    }

    /// Clears the recorded diagnostic snapshot.
    public func reset() { latest = nil }
}

extension CloudConfiguration {
    /// Preview ingress comes from the selected backend's client-config.
    public func platformPreviewAPIBaseURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        runtimeSelection?.platformOrigin
    }

    /// Artifact requests use the selected backend's platform origin.
    public func artifactsAPIBaseURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        runtimeSelection?.platformOrigin
    }

    /// Debug-only Cloud VM backend override from `CMUX_CLOUD_BACKEND`.
    ///
    /// Release builds (`#if !DEBUG`), non-debug configurations, and production-auth
    /// configurations always fail closed to `nil`.
    public func cloudBackendOverride(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> CloudBackendSelection? {
        #if DEBUG
        return Self.resolvedCloudBackendOverride(
            environment: environment,
            isDebugBuild: isDebugBuild,
            isProductionAuth: isProductionAuth
        )
        #else
        return nil
        #endif
    }

    /// Pure, testable resolver for `CMUX_CLOUD_BACKEND`.
    ///
    /// Returns `.v1` or `.v3` only when `isDebugBuild == true`, `isProductionAuth == false`,
    /// and the value is recognized (case-insensitive). Release builds, production auth,
    /// and unrecognized values always fail closed to `nil`.
    public static func resolvedCloudBackendOverride(
        environment: [String: String],
        isDebugBuild: Bool,
        isProductionAuth: Bool
    ) -> CloudBackendSelection? {
        guard isDebugBuild, !isProductionAuth else { return nil }
        return CloudBackendSelection.parse(environment[CloudBackendSelection.backendEnvVar])
    }

    /// Debug-only Cloud VM / runtime client base URL from `CMUX_CLOUD_VM_BRIDGE_BASE_URL`,
    /// falling back to ``ownerAPIBaseURL(environment:)`` when unset or rejected.
    ///
    /// Scoped strictly to the Cloud VM / machine API client so pointing a Debug build at a
    /// local Cloud v3 bridge never redirects unrelated auth, billing, teams, install, GitHub,
    /// or account endpoints. Release builds and production-auth configurations always fail
    /// closed to ``ownerAPIBaseURL(environment:)``.
    public func cloudVMClientBaseURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        let fallback = ownerAPIBaseURL(environment: environment)
        #if DEBUG
        return Self.resolvedCloudVMClientBaseURL(
            environment: environment,
            isDebugBuild: isDebugBuild,
            isProductionAuth: isProductionAuth,
            fallback: fallback
        )
        #else
        return fallback
        #endif
    }

    /// Pure, testable resolver for `CMUX_CLOUD_VM_BRIDGE_BASE_URL`.
    ///
    /// Accepts `https://` URLs or loopback `http://` URLs (`127.0.0.1`, `localhost`, `::1`)
    /// with no userinfo, query, or fragment when `isDebugBuild == true` and
    /// `isProductionAuth == false`. Any other build mode, production auth, or invalid URL
    /// fails closed to `fallback`.
    public static func resolvedCloudVMClientBaseURL(
        environment: [String: String],
        isDebugBuild: Bool,
        isProductionAuth: Bool,
        fallback: URL
    ) -> URL {
        guard isDebugBuild, !isProductionAuth else { return fallback }
        var raw = environment[CloudBackendSelection.vmBridgeBaseURLEnvVar]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        while raw.hasSuffix("/") { raw.removeLast() }
        guard !raw.isEmpty,
              let url = URL(string: raw),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return fallback
        }
        let isLoopback = host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
        guard scheme == "https" || (scheme == "http" && isLoopback) else {
            return fallback
        }
        return url
    }
}
