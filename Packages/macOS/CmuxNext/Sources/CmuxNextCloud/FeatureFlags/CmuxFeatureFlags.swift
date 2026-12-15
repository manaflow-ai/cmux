public import Foundation

/// A cmux-next feature flag evaluated by our Cloudflare Worker + PlanetScale backend
/// (`POST /v1/flags/evaluate`, `backend/apps/api/src/feature-flags/`).
///
/// Every flag declared here carries a structured flag metadata annotation checked by
/// `scripts/lint-feature-flags.py`. Call sites read the typed static descriptors below instead of
/// repeating raw key strings.
public nonisolated struct CmuxFeatureFlag: Sendable, Hashable {
    public let key: String
    public let owner: String
    public let reviewBy: String
    public let defaultBool: Bool
    public let defaultString: String?

    public init(key: String, owner: String, reviewBy: String, defaultBool: Bool = false, defaultString: String? = nil) {
        self.key = key
        self.owner = owner
        self.reviewBy = reviewBy
        self.defaultBool = defaultBool
        self.defaultString = defaultString
    }

    // FLAG(key: onboarding-pricing-wall-release, owner: lawrencecchen, reviewBy: 2027-03-07, defaultWhenUnavailable: false)
    /// Shows the Pricing Wall after Make cmux yours during cmux-next onboarding.
    public static let onboardingPricingWall = CmuxFeatureFlag(
        key: "onboarding-pricing-wall-release",
        owner: "lawrencecchen",
        reviewBy: "2027-03-07",
        defaultBool: false
    )

    // FLAG(key: onboarding-mobile-qr-release, owner: lawrencecchen, reviewBy: 2027-03-07, defaultWhenUnavailable: true)
    /// Shows the iOS QR screen (App Store) after Computer Use during cmux-next onboarding.
    public static let onboardingMobileQR = CmuxFeatureFlag(
        key: "onboarding-mobile-qr-release",
        owner: "lawrencecchen",
        reviewBy: "2027-03-07",
        defaultBool: true
    )

    // FLAG(key: onboarding-mobile-qr-url-release, owner: lucasr1b, reviewBy: 2027-03-07, defaultWhenUnavailable: https://apps.apple.com/us/app/cmux/id6783338052)
    /// Destination URL encoded into the iOS QR code during cmux-next onboarding.
    public static let onboardingMobileQRURL = CmuxFeatureFlag(
        key: "onboarding-mobile-qr-url-release",
        owner: "lucasr1b",
        reviewBy: "2027-03-07",
        defaultString: "https://apps.apple.com/us/app/cmux/id6783338052"
    )

    // FLAG(key: onboarding-cloud-release, owner: lawrencecchen, reviewBy: 2027-03-07, defaultWhenUnavailable: false)
    /// Shows the cmux Cloud onboarding flow in cmux-next onboarding.
    public static let onboardingCloud = CmuxFeatureFlag(
        key: "onboarding-cloud-release",
        owner: "lawrencecchen",
        reviewBy: "2027-03-07",
        defaultBool: false
    )

    // FLAG(key: cloud-environments-release, owner: austinywang, reviewBy: 2027-03-09, defaultWhenUnavailable: false)
    /// Shows cmux Cloud and Environments anywhere in the app: Cloud actions, the composer's Cloud and Sandboxed
    /// run modes, Cloud machines, saved Environments, and the Cloud and Projects Settings pages.
    public static let cloudEnvironments = CmuxFeatureFlag(
        key: "cloud-environments-release",
        owner: "austinywang",
        reviewBy: "2027-03-09",
        defaultBool: false
    )

    // FLAG(key: particle-inference-release, owner: austinywang, reviewBy: 2027-03-09, defaultWhenUnavailable: false)
    /// Shows Particle, cmux's free hosted non-ZDR inference: the composer's included models, the inference consent
    /// sheet, the cmux models endpoint preset, and the AI models usage meter.
    public static let particleInference = CmuxFeatureFlag(
        key: "particle-inference-release",
        owner: "austinywang",
        reviewBy: "2027-03-09",
        defaultBool: false
    )

    // FLAG(key: pricing-release, owner: austinywang, reviewBy: 2027-03-09, defaultWhenUnavailable: false)
    /// Shows pricing anywhere in the app: Upgrade to cmux Pro, Billing, plan sheets and every Upgrade pill.
    public static let pricing = CmuxFeatureFlag(
        key: "pricing-release",
        owner: "austinywang",
        reviewBy: "2027-03-09",
        defaultBool: false
    )

    /// The release gates: what every page receives as `experiments.<pageKey>` (webviews/src/experiments/releaseFlags.ts),
    /// always as an explicit `true` or `false`.
    public static let releaseGates: [(flag: CmuxFeatureFlag, pageKey: String)] = [
        (cloudEnvironments, "cloudRelease"),
        (particleInference, "particleInferenceRelease"),
        (pricing, "pricingRelease"),
    ]
}

/// One evaluated flag returned by `POST /v1/flags/evaluate`.
public nonisolated struct CmuxEvaluatedFlag: Sendable, Equatable, Codable {
    public enum Value: Sendable, Equatable, Codable {
        case bool(Bool)
        case string(String)
        case number(Double)
        case null

        public init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                self = .null
            } else if let b = try? container.decode(Bool.self) {
                self = .bool(b)
            } else if let n = try? container.decode(Double.self) {
                self = .number(n)
            } else if let s = try? container.decode(String.self) {
                self = .string(s)
            } else {
                self = .null
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .bool(let b): try container.encode(b)
            case .string(let s): try container.encode(s)
            case .number(let n): try container.encode(n)
            case .null: try container.encodeNil()
            }
        }

        public var boolValue: Bool? {
            if case .bool(let b) = self { return b }
            return nil
        }

        public var stringValue: String? {
            if case .string(let s) = self { return s }
            return nil
        }
    }

    public var key: String
    public var value: Value
    public var variant: String?
    public var reason: String
    public var revision: Int

    public init(key: String, value: Value, variant: String? = nil, reason: String = "fallthrough", revision: Int = 0) {
        self.key = key
        self.value = value
        self.variant = variant
        self.reason = reason
        self.revision = revision
    }
}

/// Wire snapshot returned by `POST /v1/flags/evaluate` and cached in UserDefaults across launches.
public nonisolated struct CmuxFeatureFlagsSnapshot: Sendable, Equatable, Codable {
    public var env: String
    public var etag: String
    public var evaluatedAt: String
    public var ttlSeconds: Int
    public var flags: [String: CmuxEvaluatedFlag]

    public init(env: String = "production", etag: String = "", evaluatedAt: String = "", ttlSeconds: Int = 300, flags: [String: CmuxEvaluatedFlag] = [:]) {
        self.env = env
        self.etag = etag
        self.evaluatedAt = evaluatedAt
        self.ttlSeconds = ttlSeconds
        self.flags = flags
    }
}

/// Network transport seam so tests never hit the live network.
public nonisolated struct CmuxFeatureFlagsTransport: Sendable {
    public var send: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    public init(send: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        self.send = send
    }

    public static let urlSession = CmuxFeatureFlagsTransport { request in
        let (data, response) = try await URLSession.cloudNoStore.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }
}

/// Off-main-actor JSON wire helpers for feature flag evaluation, snapshot caching, and exposures.
nonisolated enum CmuxFeatureFlagsWire {
    struct EvalPayload: Encodable, Sendable {
        let distinctId: String
        let installId: String
        let crashInstallId: String?
        let commit: String?
        let channel: String
        let platform: String
        let appVersion: String
        let osVersion: String
    }

    struct ExposureEntry: Encodable, Sendable {
        let key: String
        let value: CmuxEvaluatedFlag.Value
        let variant: String?
        let revision: Int
        let reason: String
        let uuid: String
    }

    struct ExposureBatch: Encodable, Sendable {
        let distinctId: String
        let installId: String
        let crashInstallId: String?
        let commit: String?
        let channel: String
        let platform: String
        let appVersion: String
        let flags: [String: CmuxEvaluatedFlag.Value]
        let exposures: [ExposureEntry]
    }

    struct FetchedSnapshot: Sendable {
        let snapshot: CmuxFeatureFlagsSnapshot
        let encoded: Data?
    }

    static func decodeSnapshot(_ data: Data) -> CmuxFeatureFlagsSnapshot? {
        try? JSONDecoder().decode(CmuxFeatureFlagsSnapshot.self, from: data)
    }

    static func fetchSnapshot(
        base: URL,
        token: String?,
        payload: EvalPayload,
        transport: CmuxFeatureFlagsTransport
    ) async -> FetchedSnapshot? {
        guard let body = try? JSONEncoder().encode(payload) else { return nil }
        var request = URLRequest(url: base.appending(path: "v1/flags/evaluate"))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(payload.appVersion, forHTTPHeaderField: "X-Cmux-Client-Version")
        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = body
        var fetched: FetchedSnapshot?
        do {
            let (data, http) = try await transport.send(request)
            if !Task.isCancelled, (200..<300).contains(http.statusCode) {
                let decoded = try JSONDecoder().decode(CmuxFeatureFlagsSnapshot.self, from: data)
                let encoded = try? JSONEncoder().encode(decoded)
                fetched = FetchedSnapshot(snapshot: decoded, encoded: encoded)
            }
        } catch {
            fetched = nil
        }
        return fetched
    }

    static func sendExposure(
        base: URL,
        token: String?,
        batch: ExposureBatch,
        transport: CmuxFeatureFlagsTransport
    ) async {
        guard let body = try? JSONEncoder().encode(batch) else { return }
        var request = URLRequest(url: base.appending(path: "v1/flags/exposures"))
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
