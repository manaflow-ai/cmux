public import CmuxConnectivityTelemetry
public import CmuxTelemetryUplink
import Foundation
import os

extension TelemetryClient {
    /// This build and phone: the app's version, build, config (from the bundle id), simulator flag, model and
    /// OS as ``ConnectivityIncidentApp`` reports them to the service, with the install id kept on the phone.
    public static func current(app: ConnectivityIncidentApp = .current(), installID: UUID = TelemetryInstallID.loadOrCreate()) -> TelemetryClient {
        TelemetryClient(installID: installID, appVersion: app.version, build: app.build, config: app.config,
                        simulator: app.simulator, model: app.model, os: app.os)
    }
}

extension LiveAPI {
    /// The telemetry uploader over this API: its base URL, session, build-space header and token provider.
    public func telemetryUploader() -> TelemetryURLSessionUploader {
        let buildSpace = buildSpace
        return TelemetryURLSessionUploader(baseURL: baseURL, session: session, token: accessToken,
                                           prepare: { try buildSpace.apply(to: &$0) })
    }
}

extension TelemetryUplink {
    /// Starts the iPhone's telemetry uplink once per process: the outbox in Application Support, uploads
    /// through `api` (the app's own service client), the kept connectivity records as `link_event`s, and the
    /// app's foreground and background. Whether anything is collected is the policy's call
    /// (``TelemetryEnablement``): until the account and the person's choice say so, nothing is.
    @MainActor
    public func startOnPhone(api: LiveAPI) {
        guard PhoneUplinkStart.claim() else { return }
        start(Configuration(client: .current(), file: Self.defaultFile(), uploader: api.telemetryUploader()))
        ConnectivityTelemetry.shared.addSink(LinkEventTelemetry.sink(into: self))
        #if canImport(UIKit)
        followApplicationState()
        #endif
    }

    /// Follows the account: signed in or not, and whether it is the cmux team's (the connectivity audience,
    /// so call it after `ConnectivityTelemetry.shared.setAccount(email:)`).
    public func followAccount(isSignedIn: Bool) {
        setAccount(isSignedIn: isSignedIn, isTeam: ConnectivityTelemetry.shared.audience == .team)
    }
}

/// ``TelemetryUplink/startOnPhone(api:)`` runs its setup once.
private struct PhoneUplinkStart {
    private static let started = OSAllocatedUnfairLock(initialState: false)

    /// True for the first caller only.
    static func claim() -> Bool {
        started.withLock { started in
            defer { started = true }
            return !started
        }
    }
}
