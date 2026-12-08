#if os(iOS)
import CmuxConnectivityTelemetry
import CmuxMobileAuth
import CmuxMobileLive
import CmuxTelemetryUplink
import Foundation

/// Starts the iPhone's telemetry uplink next to ``ConnectivityTelemetry/startOnPhone()`` and keeps it on the
/// signed-in account (docs/OBSERVABILITY.md). It uses the app's own service client: the same base URL, build
/// space and Stack token provider as every other call to the mobile API (see `LiveCoordinator.forAccount`).
@MainActor
enum PhoneTelemetryUplinkStart {
    /// Starts the uplink once, then hands it the account. Call after `ConnectivityTelemetry.shared.setAccount(email:)`
    /// so the team audience it reads is current. A mock or unconfigured app (no service URL) has no uplink.
    static func run(auth: CmuxMobileAuthModel) {
        if let base = auth.apiBaseURL {
            let api = LiveAPI(baseURL: base, buildSpace: auth.buildSpace) { [auth] in try await auth.serviceAccessToken(forceRefresh: $0) }
            TelemetryUplink.shared.startOnPhone(api: api)
        }
        TelemetryUplink.shared.followAccount(isSignedIn: auth.isResolved && auth.isSignedIn && !auth.isMock)
    }
}
#endif
