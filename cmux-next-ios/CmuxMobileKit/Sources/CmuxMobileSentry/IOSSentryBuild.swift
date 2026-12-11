public import CmuxSentryReporting
import Foundation

/// What the build says about itself: its Sentry DSN, version and build number.
public struct IOSSentryBuild: Sendable, Equatable {
    /// The Info.plist key the DSN is injected under (project.yml, from the build setting `CMUX_SENTRY_DSN`).
    public static let dsnInfoKey = "CmuxSentryDSN"

    public var config: IOSSentryConfig
    /// The DSN, or nil: absent, empty, a build setting that was never substituted, or not an https URL.
    /// A build with no DSN never starts Sentry.
    public var dsn: String?
    public var version: String
    public var build: String

    public init(config: IOSSentryConfig, dsn: String?, version: String, build: String) {
        self.config = config
        self.dsn = Self.validDSN(dsn)
        self.version = version
        self.build = build
    }

    /// The running app's build: `config` from its compile conditions, the rest from `bundle`'s Info.plist.
    public init(config: IOSSentryConfig, bundle: Bundle = .main) {
        self.init(
            config: config,
            dsn: bundle.object(forInfoDictionaryKey: Self.dsnInfoKey) as? String,
            version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
            build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        )
    }

    /// `dsn` trimmed, when it is an https URL with a key before an `@` and a project path; else nil.
    static func validDSN(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty,
              !value.contains("$("),
              let url = URL(string: value), url.scheme == "https",
              url.user?.isEmpty == false, url.host?.isEmpty == false,
              url.path.count > 1
        else { return nil }
        return value
    }

    /// The options Sentry starts with, or nil without a DSN.
    public var options: MobileSentryOptions? {
        guard let dsn else { return nil }
        return MobileSentryOptions(
            dsn: dsn,
            release: MobileSentryOptions.release(version: version, build: build),
            dist: build,
            environment: config.environment
        )
    }
}
