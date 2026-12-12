public import Foundation

/// One evaluated boolean feature flag attached to Sentry crash and hang events
/// via Sentry's first-class Feature Flags context (`contexts.flags.values`).
public nonisolated struct CrashFeatureFlag: Sendable, Equatable {
    public let key: String
    public let boolValue: Bool
    public let revision: Int
    public let reason: String

    public init(key: String, boolValue: Bool, revision: Int = 0, reason: String = "fallthrough") {
        self.key = key
        self.boolValue = boolValue
        self.revision = revision
        self.reason = reason
    }
}

/// Snapshot of active cmux-next feature flags synced into ``CrashReporter`` so Sentry
/// correlates crashes, hangs, and non-fatal guards with exact flag states and flips.
public nonisolated struct CrashFeatureFlags: Sendable, Equatable {
    public static let empty = CrashFeatureFlags(env: "", flags: [])
    /// Sentry's documented cap on feature flag evaluations per event context is 100.
    public static let maxContextFlags = 64

    public let env: String
    public let flags: [CrashFeatureFlag]

    public init(env: String, flags: [CrashFeatureFlag]) {
        self.env = env
        let deduped = Dictionary(flags.map { ($0.key, $0) }, uniquingKeysWith: { _, latest in latest })
        self.flags = Array(deduped.values.sorted { $0.key < $1.key }.prefix(Self.maxContextFlags))
    }

    public var isEmpty: Bool { flags.isEmpty }

    /// Sentry Feature Flags context payload (`event.context["flags"] = ["values": sentryContextValues]`).
    public var sentryContextValues: [[String: Any]] {
        flags.map { ["flag": $0.key, "result": $0.boolValue] }
    }

    /// Flags newly added or changed in value/revision compared to `previous`, for Sentry breadcrumbs.
    public func changedFlags(from previous: CrashFeatureFlags) -> [CrashFeatureFlag] {
        let prior = Dictionary(previous.flags.map { ($0.key, $0) }, uniquingKeysWith: { _, latest in latest })
        return flags.filter { flag in
            guard let old = prior[flag.key] else { return true }
            return old.boolValue != flag.boolValue || old.revision != flag.revision
        }
    }
}
