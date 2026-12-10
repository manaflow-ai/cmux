public import Sentry

/// The labels every cmux-next event carries, so its reports never group or
/// filter with the main app's in the shared Sentry project.
public nonisolated struct CrashEventLabels: Sendable, Equatable {
    /// The `app` tag value and the first fingerprint part.
    public static let app = "cmux-next"

    public let policy: CrashReportingPolicy

    public init(policy: CrashReportingPolicy) {
        self.policy = policy
    }

    /// Tags the event and puts `cmux-next` first in its fingerprint, so
    /// Sentry groups it into a cmux-next issue even when a stack looks like
    /// a main-app one. A fingerprint the event already has keeps its parts
    /// after the prefix.
    /// - Parameters:
    ///   - event: The event, already scrubbed: these tags and flag context are added after the scrubber.
    ///   - identity: The install, commit and team member tags (``CrashReportIdentity/tags``).
    ///   - featureFlags: Active boolean feature flags for Sentry Suspect Flags correlation.
    public func apply(
        to event: Event,
        identity: CrashReportIdentity = CrashReportIdentity(),
        featureFlags: CrashFeatureFlags = .empty
    ) {
        var tags = event.tags ?? [:]
        for (key, value) in identity.tags { tags[key] = value }
        tags["app"] = Self.app
        tags["channel"] = policy.channel?.rawValue ?? "unknown"
        if let tag = policy.devTag { tags["dev_tag"] = tag }
        if !featureFlags.isEmpty {
            if !featureFlags.env.isEmpty, tags["feature_flags_env"] == nil {
                tags["feature_flags_env"] = featureFlags.env
            }
            // Preserve crash-time flags already persisted on Sentry's Scope by KSCrash from a prior launch.
            var context = event.context ?? [:]
            if context["flags"] == nil {
                context["flags"] = ["values": featureFlags.sentryContextValues]
                event.context = context
            }
        }
        event.tags = tags
        let parts = event.fingerprint ?? ["{{ default }}"]
        if parts.first != Self.app { event.fingerprint = [Self.app] + parts }
    }
}
