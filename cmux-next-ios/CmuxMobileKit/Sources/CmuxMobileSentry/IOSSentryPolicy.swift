public import CmuxConnectivityTelemetry
public import CmuxTelemetryUplink
import Foundation

/// The build configuration, as far as who gets Sentry is concerned.
public enum IOSSentryConfig: String, Sendable, Equatable, CaseIterable {
    /// Debug and Demo: a cmux developer's own build.
    case debug = "Debug"
    /// Production and Release: a store-shaped build that is not uploaded.
    case production = "Production"
    /// TestFlight and TestFlightStaging: cmux INTERNAL, the team's build.
    case testFlight = "TestFlight"
    /// AppStore: the public app.
    case appStore = "AppStore"

    /// The Sentry environment: `dev`, `nightly` (cmux INTERNAL) or `production` (the App Store).
    public var environment: String {
        switch self {
        case .debug, .production: "dev"
        case .testFlight: "nightly"
        case .appStore: "production"
        }
    }
}

/// Whether Sentry runs, from the build, the audience and the person's choice (docs/OBSERVABILITY.md,
/// "Who sends").
///
/// The person's Share diagnostics choice (``userChoice``), once made, decides on every build and for every
/// account. Until then:
///
/// | Build | Runs when no choice is stored |
/// |---|---|
/// | Debug | always (a developer's own build; it still needs a DSN) |
/// | Production | the signed-in account is the cmux team's |
/// | TestFlight | always |
/// | AppStore | the account is the cmux team's, or the person shares diagnostics (``TelemetryPreference/appStoreShares(_:)``: their choice, else ``TelemetryPreference/appStoreDefaultOn``) |
///
/// The DSN is not part of the table: a build with no DSN never starts Sentry (``IOSSentryBuild/dsn``).
public struct IOSSentryPolicy: Sendable, Equatable {
    public var config: IOSSentryConfig
    public var audience: ConnectivityAudience
    /// ``TelemetryPreference/appStoreShares(_:)``; read only for an App Store build.
    public var appStoreShares: Bool
    /// ``TelemetryPreference/userChoice(_:)``: the person's choice on any build, nil until made.
    public var userChoice: Bool?

    public init(config: IOSSentryConfig, audience: ConnectivityAudience, appStoreShares: Bool, userChoice: Bool? = nil) {
        self.config = config
        self.audience = audience
        self.appStoreShares = appStoreShares
        self.userChoice = userChoice
    }

    /// Whether Sentry should be running now.
    public var allowsSentry: Bool {
        if let userChoice { return userChoice }
        return switch config {
        case .debug, .testFlight: true
        case .production: audience == .team
        case .appStore: audience == .team || appStoreShares
        }
    }
}
