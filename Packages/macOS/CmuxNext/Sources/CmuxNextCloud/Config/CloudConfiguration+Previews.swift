public import Foundation

/// Explicit Cloud VM backend cohort selection for Debug non-production builds.
public enum CloudBackendSelection: String, Sendable, Equatable {
    case v1, v3

    public static let requestHeader = "X-Cmux-Cloud-Backend"
    public static let resolvedResponseHeader = "X-Cmux-Resolved-Cloud-Backend"
    public static let cohortReasonResponseHeader = "X-Cmux-Cloud-Cohort-Reason"
    public static let backendEnvVar = "CMUX_CLOUD_BACKEND"
    public static let vmBridgeBaseURLEnvVar = "CMUX_CLOUD_VM_BRIDGE_BASE_URL"

    /// Parses `"v1"` or `"v3"` (case-insensitive); empty or unrecognized values fail closed to `nil`.
    public static func parse(_ raw: String?) -> CloudBackendSelection? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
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

    public init(resolvedBackend: CloudBackendSelection, cohortReason: String? = nil,
                requestedBackend: CloudBackendSelection? = nil, observedAt: Date = Date(),
                route: String = "", statusCode: Int = 200) {
        self.resolvedBackend = resolvedBackend; self.cohortReason = cohortReason
        self.requestedBackend = requestedBackend; self.observedAt = observedAt
        self.route = route; self.statusCode = statusCode
    }
}

/// Actor-isolated diagnostic store for `X-Cmux-Resolved-Cloud-Backend` and `X-Cmux-Cloud-Cohort-Reason`.
public actor CloudBackendDiagnosticState {
    public private(set) var latest: CloudBackendDiagnosticSnapshot?
    public init() {}
    public var resolvedBackend: CloudBackendSelection? { latest?.resolvedBackend }
    public var cohortReason: String? { latest?.cohortReason }

    @discardableResult
    public func record(from response: HTTPURLResponse, requestedBackend: CloudBackendSelection? = nil,
                       route: String = "", observedAt: Date = Date()) -> CloudBackendDiagnosticSnapshot? {
        record(resolvedBackend: response.value(forHTTPHeaderField: CloudBackendSelection.resolvedResponseHeader),
               cohortReason: response.value(forHTTPHeaderField: CloudBackendSelection.cohortReasonResponseHeader),
               requestedBackend: requestedBackend, route: route, statusCode: response.statusCode, observedAt: observedAt)
    }

    @discardableResult
    public func record(resolvedBackend rawBackend: String?, cohortReason rawReason: String? = nil,
                       requestedBackend: CloudBackendSelection? = nil, route: String = "",
                       statusCode: Int = 200, observedAt: Date = Date()) -> CloudBackendDiagnosticSnapshot? {
        guard let resolved = CloudBackendSelection.parse(rawBackend) else { return nil }
        let trimmedReason = rawReason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let snapshot = CloudBackendDiagnosticSnapshot(
            resolvedBackend: resolved, cohortReason: trimmedReason?.isEmpty == false ? trimmedReason : nil,
            requestedBackend: requestedBackend, observedAt: observedAt, route: route, statusCode: statusCode
        )
        latest = snapshot
        return snapshot
    }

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

    /// Debug-only Cloud VM backend override (`CMUX_CLOUD_BACKEND`). Release and production-auth builds fail closed to `nil`.
    public func cloudBackendOverride(environment: [String: String] = ProcessInfo.processInfo.environment) -> CloudBackendSelection? {
        #if DEBUG
        return Self.resolvedCloudBackendOverride(environment: environment, isDebugBuild: isDebugBuild, isProductionAuth: isProductionAuth)
        #else
        return nil
        #endif
    }

    /// Pure resolver for `CMUX_CLOUD_BACKEND`; fails closed to `nil` outside Debug non-production builds.
    public static func resolvedCloudBackendOverride(environment: [String: String], isDebugBuild: Bool,
                                                    isProductionAuth: Bool) -> CloudBackendSelection? {
        guard isDebugBuild, !isProductionAuth else { return nil }
        return CloudBackendSelection.parse(environment[CloudBackendSelection.backendEnvVar])
    }

    /// Debug-only Cloud VM client base URL (`CMUX_CLOUD_VM_BRIDGE_BASE_URL`), scoped strictly to Cloud VM calls.
    /// Release and production-auth builds always fail closed to ``ownerAPIBaseURL(environment:)``.
    public func cloudVMClientBaseURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        let fallback = ownerAPIBaseURL(environment: environment)
        #if DEBUG
        return Self.resolvedCloudVMClientBaseURL(environment: environment, isDebugBuild: isDebugBuild,
                                                 isProductionAuth: isProductionAuth, fallback: fallback)
        #else
        return fallback
        #endif
    }

    /// Pure resolver for `CMUX_CLOUD_VM_BRIDGE_BASE_URL`: bare `https://` or loopback `http://` origin only,
    /// rejecting path, userinfo, query, fragment, and ASCII control characters; fails closed to `fallback`.
    public static func resolvedCloudVMClientBaseURL(environment: [String: String], isDebugBuild: Bool,
                                                    isProductionAuth: Bool, fallback: URL) -> URL {
        guard isDebugBuild, !isProductionAuth else { return fallback }
        guard let rawValue = environment[CloudBackendSelection.vmBridgeBaseURLEnvVar],
              !rawValue.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return fallback
        }
        var raw = rawValue.trimmingCharacters(in: .whitespaces)
        while raw.hasSuffix("/") { raw.removeLast() }
        guard !raw.isEmpty, let url = URL(string: raw),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil, components.password == nil, components.path.isEmpty,
              components.query == nil, components.fragment == nil,
              let scheme = components.scheme?.lowercased(), let host = components.host?.lowercased(), !host.isEmpty else {
            return fallback
        }
        let isLoopback = host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
        return (scheme == "https" || (scheme == "http" && isLoopback)) ? url : fallback
    }
}
