import Foundation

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

/// Actor-isolated store recording the latest server-reported Cloud backend
/// (`X-Cmux-Resolved-Cloud-Backend` and optional `X-Cmux-Cloud-Cohort-Reason`)
/// so dev diagnostics, logs, and UI can inspect which backend actually served
/// recent `VMClient` requests without guessing.
public actor CloudBackendDiagnosticState {
    /// Most recently observed valid backend resolution, if any.
    public private(set) var latest: CloudBackendDiagnosticSnapshot?

    public init() {}

    /// Convenience accessor for the latest resolved backend (`v1` or `v3`).
    public var resolvedBackend: CloudBackendSelection? {
        latest?.resolvedBackend
    }

    /// Convenience accessor for the latest server cohort reason, if reported.
    public var cohortReason: String? {
        latest?.cohortReason
    }

    /// Parses `X-Cmux-Resolved-Cloud-Backend` and optional
    /// `X-Cmux-Cloud-Cohort-Reason` from an HTTP response.
    ///
    /// Returns `nil` without overwriting prior state when the response omits
    /// `X-Cmux-Resolved-Cloud-Backend` or sends an unrecognized value.
    @discardableResult
    public func record(
        from response: HTTPURLResponse,
        requestedBackend: CloudBackendSelection? = nil,
        route: String = "",
        observedAt: Date = Date()
    ) -> CloudBackendDiagnosticSnapshot? {
        guard let resolved = CloudBackendSelection.parse(
            response.value(forHTTPHeaderField: CloudBackendSelection.resolvedResponseHeader)
        ) else {
            return nil
        }

        let rawReason = response
            .value(forHTTPHeaderField: CloudBackendSelection.cohortReasonResponseHeader)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = rawReason?.isEmpty == false ? rawReason : nil

        let snapshot = CloudBackendDiagnosticSnapshot(
            resolvedBackend: resolved,
            cohortReason: reason,
            requestedBackend: requestedBackend,
            observedAt: observedAt,
            route: route,
            statusCode: response.statusCode
        )
        latest = snapshot
        return snapshot
    }

    /// Clears the recorded diagnostic snapshot.
    public func reset() {
        latest = nil
    }
}

/// Bound endpoint and Debug backend selection for a single `VMClient` request,
/// so shared reads, transport attempts, and mutation invalidations agree on one route.
struct VMRequestRoute: Sendable, Equatable {
    let baseURL: URL
    let backendSelection: CloudBackendSelection?
    let hasCustomEndpointOverride: Bool

    /// Key component distinguishing Debug backend/bridge overrides in
    /// `CloudReadRequestCoordinator` while keeping default (unoverridden) reads `nil`.
    var readCoordinatorKey: String? {
        #if DEBUG
        guard backendSelection != nil || hasCustomEndpointOverride else {
            return nil
        }
        return "\(baseURL.absoluteString)|\(backendSelection?.rawValue ?? "default")"
        #else
        return nil
        #endif
    }
}

extension VMClient {
    /// Attaches `X-Cmux-Cloud-Backend` to an outbound request only in Debug
    /// builds when an explicit selection is active and no explicit per-request
    /// header was already provided. Returns the backend selection actually
    /// carried on the wire (always `nil` in Release builds).
    @discardableResult
    static func applyCloudBackendHeader(
        to request: inout URLRequest,
        selection: CloudBackendSelection?,
        isDebugBuild: Bool = AuthEnvironment.isDebugBuild
    ) -> CloudBackendSelection? {
        guard isDebugBuild else {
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

    nonisolated func resolvedRequestCloudBackend() -> CloudBackendSelection? {
        #if DEBUG
        return cloudBackendOverrideProvider()
        #else
        return nil
        #endif
    }

    nonisolated func resolvedRequestRoute() -> VMRequestRoute {
        let baseURL = vmAPIBaseURLProvider()
        #if DEBUG
        let selection = cloudBackendOverrideProvider()
        return VMRequestRoute(
            baseURL: baseURL,
            backendSelection: selection,
            hasCustomEndpointOverride: baseURL != AuthEnvironment.vmAPIBaseURL
        )
        #else
        return VMRequestRoute(
            baseURL: baseURL,
            backendSelection: nil,
            hasCustomEndpointOverride: false
        )
        #endif
    }

    func recordCloudBackendDiagnostics(
        from response: HTTPURLResponse,
        requestedBackend: CloudBackendSelection?,
        path: String
    ) async {
        let route = VMClientTelemetry.normalizedRoute(path: path)
        await cloudBackendDiagnostics.record(
            from: response,
            requestedBackend: requestedBackend,
            route: route
        )
    }
}
