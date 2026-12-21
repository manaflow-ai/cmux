import Foundation
import os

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

/// Thread-safe store recording the latest server-reported Cloud backend
/// (`X-Cmux-Resolved-Cloud-Backend` and optional `X-Cmux-Cloud-Cohort-Reason`)
/// so dev diagnostics, logs, and UI can inspect which backend actually served
/// recent `VMClient` requests without guessing.
public final class CloudBackendDiagnosticState: Sendable {
    private let state = OSAllocatedUnfairLock<CloudBackendDiagnosticSnapshot?>(initialState: nil)

    public init() {}

    /// Most recently observed valid backend resolution, if any.
    public var latest: CloudBackendDiagnosticSnapshot? {
        state.withLock { $0 }
    }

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
        state.withLock { $0 = snapshot }
        return snapshot
    }

    /// Clears the recorded diagnostic snapshot.
    public func reset() {
        state.withLock { $0 = nil }
    }
}

extension VMClient {
    /// Attaches `X-Cmux-Cloud-Backend` to an outbound request only in Debug
    /// builds when an explicit selection is active. Release builds never attach
    /// this header.
    static func applyCloudBackendHeader(
        to request: inout URLRequest,
        selection: CloudBackendSelection?,
        isDebugBuild: Bool = AuthEnvironment.isDebugBuild
    ) {
        guard isDebugBuild, let selection else { return }
        if request.value(forHTTPHeaderField: CloudBackendSelection.requestHeader) == nil {
            request.setValue(selection.rawValue, forHTTPHeaderField: CloudBackendSelection.requestHeader)
        }
    }

    nonisolated func resolvedRequestCloudBackend() -> CloudBackendSelection? {
        #if DEBUG
        return cloudBackendOverrideProvider()
        #else
        return nil
        #endif
    }

    nonisolated func recordCloudBackendDiagnostics(
        from response: HTTPURLResponse,
        requestedBackend: CloudBackendSelection?,
        path: String
    ) {
        let route = VMClientTelemetry.normalizedRoute(path: path)
        cloudBackendDiagnostics.record(
            from: response,
            requestedBackend: requestedBackend,
            route: route
        )
    }
}
