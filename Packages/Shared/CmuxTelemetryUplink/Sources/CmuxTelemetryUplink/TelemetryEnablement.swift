public import Foundation

/// Whether this phone collects and sends telemetry now (OBSERVABILITY.md, "Who sends"). A pure
/// value: the uplink builds one from the build, the account and the person's choice whenever
/// one of them changes, and everything it decides is in ``isEnabled``.
///
/// The person's Share diagnostics choice (``userChoice``), once made, decides on every build and for every
/// account. Until then the build's default applies:
///
/// | Build | Sends when no choice is stored |
/// |---|---|
/// | Debug (dev builds, simulators) | the developer switch or `CMUX_TELEMETRY_UPLINK=1` is on, whoever is signed in |
/// | TestFlight (cmux INTERNAL) | always |
/// | App Store, Production | signed in as the cmux team, else `TelemetryPreference.appStoreShares()` |
///
/// A Debug build's developer switch still sends after the person said no: it is the developer's own override.
/// The App Store default lives in ``TelemetryPreference``, not here.
public struct TelemetryEnablement: Sendable, Equatable {
    public var config: TelemetryBuildConfig
    /// Whether the signed-in account is the cmux team's (`ConnectivityTelemetry.shared.audience == .team`).
    public var isTeam: Bool
    /// `TelemetryPreference.appStoreShares()`: the person's Share diagnostics choice, else the App Store default.
    public var appStoreShares: Bool
    /// The developer switch (Debug builds only): `devswitch.telemetry.uplink` is `on` or the environment sets it.
    public var developerSwitch: Bool
    /// `TelemetryPreference.userChoice()`: the person's Share diagnostics choice, nil until they make one.
    public var userChoice: Bool?

    public init(config: TelemetryBuildConfig, isTeam: Bool, appStoreShares: Bool, developerSwitch: Bool,
                userChoice: Bool? = nil) {
        self.config = config
        self.isTeam = isTeam
        self.appStoreShares = appStoreShares
        self.developerSwitch = developerSwitch
        self.userChoice = userChoice
    }

    public var isEnabled: Bool {
        if config == .debug, developerSwitch { return true }
        if let userChoice { return userChoice }
        return switch config {
        // A dev build is quiet unless asked: tests, simulators and CI sign in as team accounts too.
        case .debug: developerSwitch
        case .testFlight: true
        case .appStore, .production: isTeam || appStoreShares
        }
    }
}

/// Whether a send may go now (OBSERVABILITY.md principle 5): not on Low Data Mode or Low Power Mode
/// unless the outbox has grown past ``largeOutboxBytes``. Collection is never deferred, only the send.
public struct TelemetryConditions: Sendable, Equatable {
    /// Low Data Mode (`NWPath.isConstrained`).
    public var isConstrained: Bool
    public var isLowPower: Bool

    public static let normal = TelemetryConditions(isConstrained: false, isLowPower: false)

    /// A send waits on a saving mode until the outbox is this large.
    public static let largeOutboxBytes = 256 * 1024

    public init(isConstrained: Bool, isLowPower: Bool) {
        self.isConstrained = isConstrained
        self.isLowPower = isLowPower
    }

    public func allowsSend(outboxBytes: Int) -> Bool {
        if !isConstrained && !isLowPower { return true }
        return outboxBytes >= Self.largeOutboxBytes
    }
}

/// The service's remote dial, from `/v1/health`'s `telemetry` object (`{enabled, sample_every}`).
/// A missing object is the default: on, every record.
public struct TelemetryRemotePolicy: Sendable, Equatable {
    public var enabled: Bool
    /// One in this many non-failure `link_event` records is kept; failures and every other kind always.
    public var sampleEvery: Int

    public static let `default` = TelemetryRemotePolicy(enabled: true, sampleEvery: 1)

    public init(enabled: Bool, sampleEvery: Int) {
        self.enabled = enabled
        self.sampleEvery = max(1, sampleEvery)
    }

    /// Reads a `/v1/health` body. Anything it does not say is the default.
    public init(healthBody data: Data) {
        struct Health: Decodable {
            struct Telemetry: Decodable {
                var enabled: Bool?
                var sampleEvery: Int?
                enum CodingKeys: String, CodingKey { case enabled, sampleEvery = "sample_every" }
            }
            var telemetry: Telemetry?
        }
        let telemetry = (try? JSONDecoder().decode(Health.self, from: data))?.telemetry
        self.init(enabled: telemetry?.enabled ?? true, sampleEvery: telemetry?.sampleEvery ?? 1)
    }
}
