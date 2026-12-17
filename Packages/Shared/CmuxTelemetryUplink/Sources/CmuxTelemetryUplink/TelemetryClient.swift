import Foundation

/// The build's distribution, from `ConnectivityIncidentApp.config` (the bundle id decides):
/// `AppStore`, `TestFlight` (cmux INTERNAL), `Production` (the hand-installed production
/// verification build) or `Debug` (Debug, Demo and every dev tag).
public enum TelemetryBuildConfig: String, Sendable, Equatable, Codable, CaseIterable {
    case appStore = "AppStore"
    case testFlight = "TestFlight"
    case production = "Production"
    case debug = "Debug"

    /// An unknown name is a debug build: it sends nothing without the developer switch. `Beta` (cmux β,
    /// `com.cmux.app.beta`, the public TestFlight beta) is the AppStore configuration under its own bundle
    /// id, so it follows the App Store's rule; its uploads keep `config: "Beta"`.
    public init(name: String) {
        self = name == "Beta" ? .appStore : Self(rawValue: name) ?? .debug
    }

    /// The `client.channel` this build reports (OBSERVABILITY.md): TestFlight and INTERNAL builds are
    /// `nightly`, the App Store and the production build `production`, every dev build `dev`.
    public var channel: TelemetryChannel {
        switch self {
        case .appStore, .production: .production
        case .testFlight: .nightly
        case .debug: .dev
        }
    }
}

/// `client.channel`. Not the backend environment: datasets follow the backend, this is a field.
public enum TelemetryChannel: String, Sendable, Equatable, Codable, CaseIterable {
    case dev
    case nightly
    case production
}

/// The `client` block of every upload: who sent it, never the account.
public struct TelemetryClient: Sendable, Equatable, Codable {
    /// A random id made on the first launch and kept on the phone. Not the account, not a device id.
    public var installID: UUID
    /// A random id per launch.
    public var sessionID: UUID
    public var channel: TelemetryChannel
    public var appVersion: String
    public var build: String
    public var config: String
    public var simulator: Bool
    public var model: String
    public var os: String

    enum CodingKeys: String, CodingKey {
        case installID = "install_id"
        case sessionID = "session_id"
        case channel
        case appVersion = "app_version"
        case build, config, simulator, model, os
    }

    public init(installID: UUID, sessionID: UUID = UUID(), appVersion: String, build: String, config: String,
                simulator: Bool, model: String, os: String) {
        self.installID = installID
        self.sessionID = sessionID
        self.channel = TelemetryBuildConfig(name: config).channel
        self.appVersion = appVersion
        self.build = build
        self.config = config
        self.simulator = simulator
        self.model = model
        self.os = os
    }

    /// The build this client reports, as the `TelemetryBuildConfig` of its `config`.
    public var buildConfig: TelemetryBuildConfig { TelemetryBuildConfig(name: config) }

    /// `ABCD-1234`: the first eight hex characters of the install id, upper case.
    public var diagnosticCode: String { Self.diagnosticCode(for: installID) }

    public static func diagnosticCode(for installID: UUID) -> String {
        let hex = installID.uuidString.replacingOccurrences(of: "-", with: "").prefix(8)
        return "\(hex.prefix(4))-\(hex.suffix(4))"
    }
}

/// The install id, kept in `UserDefaults` so it survives launches (and goes with the app's
/// data, so a deleted app starts over with a new one).
public struct TelemetryInstallID {
    public init() {}
    public static let key = "diagnostics.install_id"

    /// The stored id, made and stored on first use.
    public static func loadOrCreate(_ defaults: UserDefaults = .standard) -> UUID {
        if let text = defaults.string(forKey: key), let id = UUID(uuidString: text) { return id }
        let id = UUID()
        defaults.set(id.uuidString, forKey: key)
        return id
    }
}
