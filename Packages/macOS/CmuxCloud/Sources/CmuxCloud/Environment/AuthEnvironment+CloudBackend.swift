import Foundation

/// Explicit Cloud VM backend selection for Debug/internal dogfood builds.
///
/// Release builds never attach `X-Cmux-Cloud-Backend` and always rely on the
/// server's default cohort routing.
public enum CloudBackendSelection: String, Sendable, Equatable {
    case v1
    case v3

    /// Request header sent by Debug builds when an explicit backend override is active.
    public static let requestHeader = "X-Cmux-Cloud-Backend"

    /// Diagnostic response header naming the backend that served the request.
    public static let resolvedResponseHeader = "X-Cmux-Resolved-Cloud-Backend"

    /// Optional diagnostic response header explaining why the cohort router picked that backend.
    public static let cohortReasonResponseHeader = "X-Cmux-Cloud-Cohort-Reason"

    /// Parses a raw env/header token (`"v1"` or `"v3"`, case-insensitive).
    /// Unknown or empty values fail closed to `nil`.
    public static func parse(_ raw: String?) -> CloudBackendSelection? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return CloudBackendSelection(rawValue: trimmed.lowercased())
    }
}

extension AuthEnvironment {
    /// Debug-only backend override from `CMUX_CLOUD_BACKEND` (process env or
    /// allowlisted Debug dev-profile / `~/.cmux-dev.env`).
    ///
    /// Shipping Release builds compile this unconditionally to `nil`.
    public static var cloudBackendOverride: CloudBackendSelection? {
        #if DEBUG
        return cloudBackendOverride(environment: runtimeEnvironment, isDebugBuild: true)
        #else
        return nil
        #endif
    }

    /// Evaluates `CMUX_CLOUD_BACKEND` against the supplied environment using
    /// the current compilation mode. Release builds always return `nil`.
    public static func cloudBackendOverride(
        environment: [String: String]
    ) -> CloudBackendSelection? {
        #if DEBUG
        return cloudBackendOverride(environment: environment, isDebugBuild: true)
        #else
        return nil
        #endif
    }

    /// Pure, testable resolver for `CMUX_CLOUD_BACKEND`.
    ///
    /// Returns `.v1` or `.v3` only when `isDebugBuild == true` and the value is
    /// recognized (case-insensitive). Release builds (`isDebugBuild == false`)
    /// and unknown values always fail closed to `nil`.
    public static func cloudBackendOverride(
        environment: [String: String],
        isDebugBuild: Bool
    ) -> CloudBackendSelection? {
        guard isDebugBuild else { return nil }
        return CloudBackendSelection.parse(environment["CMUX_CLOUD_BACKEND"])
    }

    /// Debug-only VM-client base URL override from `CMUX_CLOUD_VM_BRIDGE_BASE_URL`
    /// (process env or allowlisted Debug dev-profile / `~/.cmux-dev.env`), falling
    /// back to `vmAPIBaseURL` when unset.
    ///
    /// Scoped exclusively to `VMClient` so routing Debug VM requests to a local
    /// Cloud v3 bridge never redirects unrelated Cloud clients (`TeamsClient`,
    /// `AIAccountsClient`, `CoderouterClient`, `RemotesClient`, `MachineUsageClient`).
    ///
    /// Release builds and production-auth Debug builds always pin to `https://cmux.com`.
    public static var cloudVMClientBaseURL: URL {
        #if DEBUG
        return resolvedCloudVMClientBaseURL(
            environment: runtimeEnvironment,
            isDebugBuild: true,
            fallback: vmAPIBaseURL
        )
        #else
        return URL(string: "https://cmux.com")!
        #endif
    }

    /// Pure, testable resolver for `CMUX_CLOUD_VM_BRIDGE_BASE_URL`.
    ///
    /// Returns the canonicalized override URL only in Debug development-auth builds
    /// when `CMUX_CLOUD_VM_BRIDGE_BASE_URL` is a valid `http://` or `https://` URL
    /// with a non-empty host. Release builds and `CMUX_AUTH_ENVIRONMENT=production`
    /// always pin to `https://cmux.com`. Unset or invalid overrides fall back to
    /// `fallback`.
    public static func resolvedCloudVMClientBaseURL(
        environment: [String: String],
        isDebugBuild: Bool,
        fallback: URL
    ) -> URL {
        if !isDebugBuild
            || resolvedStackAuthEnvironment(
                environment: environment,
                isDebugBuild: isDebugBuild
            ) == .production {
            return URL(string: "https://cmux.com")!
        }
        guard let raw = environment["CMUX_CLOUD_VM_BRIDGE_BASE_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return fallback
        }
        return canonicalizedLoopbackURL(url)
    }
}
