public import Foundation

/// Closed-schema product analytics events sent via `POST /v1/flags/events` so PostHog funnels
/// and Axiom logs automatically correlate with every active `$feature/<key>` flag, Sentry
/// `crash_install_id`, build `commit`, and verified signed-in user identity.
public nonisolated enum CmuxFlagAnalyticsEvent: String, Sendable {
    case onboardingStarted = "onboarding_started"
    case onboardingStageViewed = "onboarding_stage_viewed"
    case onboardingCTAClicked = "onboarding_cta_clicked"
    case onboardingFinished = "onboarding_finished"
}

extension CmuxFeatureFlagsWire {
    struct ProductEventEntry: Encodable, Sendable {
        let event: String
        let properties: [String: String]
        let uuid: String
    }

    struct ProductEventBatch: Encodable, Sendable {
        let distinctId: String
        let installId: String
        let crashInstallId: String?
        let commit: String?
        let channel: String
        let platform: String
        let appVersion: String
        let flags: [String: CmuxEvaluatedFlag.Value]
        let events: [ProductEventEntry]
    }

    static func sendEvents(
        base: URL,
        token: String?,
        batch: ProductEventBatch,
        transport: CmuxFeatureFlagsTransport
    ) async {
        guard let body = try? JSONEncoder().encode(batch) else { return }
        var request = URLRequest(url: base.appending(path: "v1/flags/events"))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = body
        _ = try? await transport.send(request)
    }
}

public extension CmuxFeatureFlagsStore {
    /// Current effective flag map (remote/cached snapshot merged with local `CMUX_FEATURE_FLAGS` overrides).
    func effectiveFlagValues() -> [String: CmuxEvaluatedFlag.Value] {
        var merged = snapshot.flags.mapValues(\.value)
        for (k, v) in localOverrides {
            merged[k] = v
        }
        return merged
    }

    /// Environment label only when a remote or cached snapshot has actually been loaded.
    var effectiveEnvironment: String {
        (hasLoadedRemote || !snapshot.evaluatedAt.isEmpty) ? snapshot.env : ""
    }

    /// Current effective boolean flags with revision and reason metadata, for Sentry correlation.
    func effectiveBooleanFlags() -> [(key: String, boolValue: Bool, revision: Int, reason: String)] {
        var byKey: [String: (boolValue: Bool, revision: Int, reason: String)] = [:]
        for (key, flag) in snapshot.flags {
            if let b = flag.value.boolValue {
                byKey[key] = (b, flag.revision, flag.reason)
            }
        }
        for (key, val) in localOverrides {
            if let b = val.boolValue {
                byKey[key] = (b, 0, "local_override")
            } else {
                byKey.removeValue(forKey: key)
            }
        }
        return byKey.keys.sorted().compactMap { key in
            byKey[key].map { (key: key, boolValue: $0.boolValue, revision: $0.revision, reason: $0.reason) }
        }
    }

    /// Emits a closed-schema product funnel event via `POST /v1/flags/events` (consent-gated),
    /// enriched with all active feature flags, Sentry `crashInstallID`, build `commit`, and
    /// verified Bearer identity when signed in.
    func trackEvent(_ event: String, properties: [String: String] = [:]) {
        guard telemetryAllowed() else { return }
        guard let base = allowedAPIBaseURL() else { return }
        let batch = CmuxFeatureFlagsWire.ProductEventBatch(
            distinctId: installID,
            installId: installID,
            crashInstallId: crashInstallID,
            commit: commit,
            channel: channel,
            platform: "macos",
            appVersion: appVersion,
            flags: effectiveFlagValues(),
            events: [
                CmuxFeatureFlagsWire.ProductEventEntry(
                    event: event,
                    properties: properties,
                    uuid: UUID().uuidString.lowercased()
                ),
            ]
        )
        let accessToken = self.accessToken
        let transport = self.transport
        // task-owner: fire-and-forget telemetry post with 5s timeout; no cancellation handle needed.
        Task {
            let token = await accessToken?()
            await Task.detached(priority: .utility) {
                await CmuxFeatureFlagsWire.sendEvents(base: base, token: token, batch: batch, transport: transport)
            }.value
        }
    }
}
