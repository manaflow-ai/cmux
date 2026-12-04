import CmuxNextCompat
public import Foundation

/// Whether this launch sends crash reports, and how they are labeled.
///
/// The consent rule: the person's `sendAnonymousTelemetry` choice (off until
/// the person turns it on: a fresh install sends nothing; a cmux team member's NIGHTLY is the one
/// exception, ``crashReportsOptIn(in:bundleID:isDebugBuild:)``), the `DisableTelemetry` managed policy
/// winning over it, read once per launch, never inside a test process, and
/// only for a build that identifies as cmux (forks keep the public source
/// and its DSN; their reports must not reach us).
///
/// DEV builds (Debug compiles and debug/staging bundles) stay off unless
/// ``devOptInKey`` is `1`.
///
/// The labels keep cmux-next reports apart from the main app's, which
/// shares the Sentry project: a `-next` environment per channel (`dev` for
/// DEV builds and tags), a `cmux-next@<version>+<build>` release, and an
/// `app: cmux-next` tag (``CrashEventLabels``).
public nonisolated struct CrashReportingPolicy: Sendable, Equatable {
    /// The build channel, from the bundle identifier.
    public enum Channel: String, Sendable, Equatable {
        case dev
        case nightly
        case rc
        case release

        /// The Sentry environment: never the main app's `development` or
        /// `production`.
        public var environment: String {
            switch self {
            case .dev: "dev"
            case .nightly: "nightly-next"
            case .rc: "rc-next"
            case .release: "release-next"
            }
        }
    }

    /// The `UserDefaults` key of the anonymous telemetry choice, shared with
    /// the main app and the iOS app (one choice per bundle domain).
    public static let telemetryKey = "sendAnonymousTelemetry"
    /// The managed policy key that turns telemetry off for every channel.
    public static let disableTelemetryPolicyKey = "DisableTelemetry"
    /// DEV builds report only with this set to `1` (E2E proofs): deliberate
    /// test crashes from many lanes must not reach the production project.
    /// A `CMUX_NEXT_` name, because the app strips other inherited `CMUX`
    /// variables at launch (LaunchIdentity.stripInheritedEnvironment).
    public static let devOptInKey = "CMUX_NEXT_DEV_SENTRY"
    /// The stable bundle identifier every cmux build descends from.
    public static let baseBundleID = "com.cmuxterm.app"

    /// Nil for a build that does not identify as cmux.
    public let channel: Channel?
    public let shouldStart: Bool
    /// `cmux-next@<CFBundleShortVersionString>+<CFBundleVersion>`.
    public let release: String
    /// `CFBundleVersion`.
    public let dist: String
    /// The tag of a tagged DEV or NIGHTLY bundle (`com.cmuxterm.app.debug.<tag>`).
    public let devTag: String?

    public var environment: String { channel?.environment ?? "unknown" }

    /// Every channel crashes at an Objective-C exception's throw site
    /// (cx-r3q, CrashOnExceptions; Release and RC since 2026-10-08).
    public var crashesOnExceptions: Bool { channel != nil }

    public init(
        bundleID: String?,
        shortVersion: String,
        build: String,
        isDebugBuild: Bool,
        telemetryOptIn: Bool,
        managedDisablesTelemetry: Bool,
        processEnvironment: [String: String],
        processName: String
    ) {
        let identity = Self.identity(bundleID: bundleID, isDebugBuild: isDebugBuild)
        channel = identity?.channel
        devTag = identity?.tag
        release = "cmux-next@\(shortVersion)+\(build)"
        dist = build
        let devAllowed = identity?.channel != .dev || processEnvironment[Self.devOptInKey] == "1"
        shouldStart = identity != nil && devAllowed && telemetryOptIn && !managedDisablesTelemetry
            && !Self.isTestProcess(processEnvironment, processName: processName)
    }

    /// The person's choice in `defaults`: off until the person turns it on (Settings > Privacy and
    /// Security > Send Crash Reports and Analytics writes it, `AnonymousTelemetryConsent`). A
    /// fresh install, with the key unset, sends nothing (Leo, 2026-11-24: "whatever we do, we need
    /// to make sure it's opt out by defautl i assume?").
    public static func telemetryOptIn(in defaults: UserDefaults) -> Bool {
        (defaults.object(forKey: telemetryKey) as? Bool) ?? false
    }

    /// Whether this launch sends crash reports: the person's choice in `defaults` when they made
    /// one (on or off). With no choice, a NIGHTLY build sends crash reports on a Mac whose last
    /// signed-in account was a member of the cmux team (``CrashReportIdentity/cmuxTeamMemberKey``),
    /// so the people who build cmux see their own dogfood crashes. Everyone else, and every other
    /// channel, stays off until the person turns it on (#55065). Only the crash reporter reads this
    /// (with it, every report gated on its start: hangs, lag spikes, memory pressure, browser
    /// failures, stall counts); hang report invitations and analytics keep ``telemetryOptIn(in:)``.
    /// - Parameters:
    ///   - defaults: The app's own defaults.
    ///   - bundleID: The bundle identifier (its channel).
    ///   - isDebugBuild: Whether this is a Debug compile (always the DEV channel).
    public static func crashReportsOptIn(in defaults: UserDefaults, bundleID: String?, isDebugBuild: Bool) -> Bool {
        if let choice = defaults.object(forKey: telemetryKey) as? Bool { return choice }
        guard identity(bundleID: bundleID, isDebugBuild: isDebugBuild)?.channel == .nightly else { return false }
        return defaults.bool(forKey: CrashReportIdentity.cmuxTeamMemberKey)
    }

    /// The channel and tag of a cmux bundle, or nil for a foreign build.
    static func identity(bundleID: String?, isDebugBuild: Bool) -> (channel: Channel, tag: String?)? {
        guard let id = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty,
              id == baseBundleID || id.hasPrefix(baseBundleID + ".") else { return nil }
        let rest = id == baseBundleID ? "" : String(id.dropFirst(baseBundleID.count + 1))
        let parts = rest.split(separator: ".", maxSplits: 1).map(String.init)
        let tag = parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil
        if isDebugBuild { return (.dev, tag) }
        switch parts.first {
        case nil: return (.release, nil)
        case "nightly": return (.nightly, tag)
        case "rc": return (.rc, tag)
        default: return (.dev, tag)  // debug, staging and other descendants
        }
    }

    /// The shared test-process rule (``TestProcess``: the `swift test` runners, XCTest, UI and E2E test
    /// launches, `CMUX_TEST_PROCESS=1`), unless `CMUX_TEST_SENTRY_ENABLED=1`, which lets a test that
    /// means to send do so. Opt-in hang reports use the same rule, so no test run of a NIGHTLY bundle
    /// sends one.
    ///
    /// - Parameters:
    ///   - environment: The process environment.
    ///   - processName: The process name (`ProcessInfo.processName`), this process's by default.
    /// - Returns: Whether this is a test process.
    public static func isTestProcess(_ environment: [String: String],
                                     processName: String = ProcessInfo.processInfo.processName) -> Bool {
        if environment["CMUX_TEST_SENTRY_ENABLED"] == "1" { return false }
        return TestProcess(processName: processName, environment: environment).matches
    }
}
