public import Foundation
public import Observation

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

    // FLAG(key: onboarding-mobile-qr-release, owner: lawrencecchen, reviewBy: 2027-03-07, defaultWhenUnavailable: false)
    /// Shows the iOS QR screen (TestFlight) after Computer Use during cmux-next onboarding.
    public static let onboardingMobileQR = CmuxFeatureFlag(
        key: "onboarding-mobile-qr-release",
        owner: "lawrencecchen",
        reviewBy: "2027-03-07",
        defaultBool: false
    )

    // FLAG(key: onboarding-cloud-release, owner: lawrencecchen, reviewBy: 2027-03-07, defaultWhenUnavailable: false)
    /// Shows the cmux Cloud onboarding flow in cmux-next onboarding.
    public static let onboardingCloud = CmuxFeatureFlag(
        key: "onboarding-cloud-release",
        owner: "lawrencecchen",
        reviewBy: "2027-03-07",
        defaultBool: false
    )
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
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }
}

/// Observable runtime client for cmux-next feature flags.
///
/// Design:
/// - Never blocks first paint: `refreshInBackground()` runs asynchronously at launch and updates
///   `snapshot` once the edge replies.
/// - Safe offline defaults: restores the last cached snapshot from `UserDefaults` at init and falls
///   back to each flag's `defaultBool` / `defaultString` when unavailable.
/// - Local dev override: `CMUX_FEATURE_FLAGS="key1=true,key2=false"` wins over remote values.
/// - Lazy analytics exposures: reading a flag records a deduped `$feature_flag_called` exposure via
///   `POST /v1/flags/exposures` only when telemetry consent is enabled.
@MainActor
@Observable
public final class CmuxFeatureFlagsStore {
    public static let envOverrideKey = "CMUX_FEATURE_FLAGS"
    private static let installIDDefaultsKey = "cmux.featureFlags.installId"
    private static let cacheDefaultsKeyPrefix = "cmux.featureFlags.snapshot."

    public private(set) var snapshot: CmuxFeatureFlagsSnapshot
    public private(set) var hasLoadedRemote = false

    @ObservationIgnored private let apiBaseURL: @MainActor () -> URL?
    @ObservationIgnored private let accessToken: @MainActor () async -> String?
    @ObservationIgnored private let telemetryAllowed: @MainActor () -> Bool
    @ObservationIgnored private let channel: String
    @ObservationIgnored private let appVersion: String
    @ObservationIgnored private let osVersion: String
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let cacheKey: String
    @ObservationIgnored private let installID: String
    @ObservationIgnored private let localOverrides: [String: CmuxEvaluatedFlag.Value]
    @ObservationIgnored private let transport: CmuxFeatureFlagsTransport
    @ObservationIgnored private var reportedExposures: Set<String> = []
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var onUpdateHooks: [UUID: @MainActor () -> Void] = [:]

    public init(
        apiBaseURL: @escaping @MainActor () -> URL?,
        accessToken: @escaping @MainActor () async -> String? = { nil },
        telemetryAllowed: @escaping @MainActor () -> Bool = { false },
        channel: String = CmuxFeatureFlagsStore.detectChannel(),
        appVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0",
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        transport: CmuxFeatureFlagsTransport = .urlSession
    ) {
        self.apiBaseURL = apiBaseURL
        self.accessToken = accessToken
        self.telemetryAllowed = telemetryAllowed
        self.channel = channel
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.defaults = defaults
        self.cacheKey = Self.cacheDefaultsKeyPrefix + channel
        self.transport = transport
        self.localOverrides = Self.parseOverrides(environment[Self.envOverrideKey])

        if let existing = defaults.string(forKey: Self.installIDDefaultsKey), !existing.isEmpty {
            self.installID = existing
        } else {
            let fresh = "inst_\(UUID().uuidString.lowercased())"
            defaults.set(fresh, forKey: Self.installIDDefaultsKey)
            self.installID = fresh
        }

        if let data = defaults.data(forKey: cacheKey),
           let cached = try? JSONDecoder().decode(CmuxFeatureFlagsSnapshot.self, from: data) {
            self.snapshot = cached
        } else {
            self.snapshot = CmuxFeatureFlagsSnapshot()
        }
    }

    /// Reads a boolean flag without emitting an exposure event (e.g. for state hydration before a screen is reached).
    public func peekBool(_ flag: CmuxFeatureFlag) -> Bool {
        if let override = localOverrides[flag.key]?.boolValue {
            return override
        }
        return snapshot.flags[flag.key]?.value.boolValue ?? flag.defaultBool
    }

    /// Evaluates a boolean flag and emits a lazy deduped exposure once remote or cached flag data is present.
    public func bool(_ flag: CmuxFeatureFlag) -> Bool {
        if let override = localOverrides[flag.key]?.boolValue {
            return override
        }
        let evaluated = snapshot.flags[flag.key]
        let value = evaluated?.value.boolValue ?? flag.defaultBool
        if hasLoadedRemote || evaluated != nil {
            recordExposureIfNeeded(key: flag.key, value: .bool(value), evaluated: evaluated)
        }
        return value
    }

    /// Evaluates a string/multivariate flag and emits a lazy deduped exposure once remote or cached flag data is present.
    public func string(_ flag: CmuxFeatureFlag) -> String? {
        if let override = localOverrides[flag.key]?.stringValue {
            return override
        }
        let evaluated = snapshot.flags[flag.key]
        let value = evaluated?.variant ?? evaluated?.value.stringValue ?? flag.defaultString
        if let value, hasLoadedRemote || evaluated != nil {
            recordExposureIfNeeded(key: flag.key, value: .string(value), evaluated: evaluated)
        }
        return value
    }

    /// Registers a callback fired whenever a fresh remote snapshot lands; returns a MainActor unsubscribe handle.
    @discardableResult
    public func observeUpdates(_ handler: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        let id = UUID()
        onUpdateHooks[id] = handler
        return { @MainActor [weak self] in self?.onUpdateHooks.removeValue(forKey: id) }
    }

    /// Fires a non-blocking background refresh against `POST /v1/flags/evaluate`.
    public func refreshInBackground() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            await self?.refresh()
        }
    }

    private static func isAllowedOrigin(_ url: URL) -> Bool {
        if url.scheme == "https" { return true }
        return url.scheme == "http" && (url.host == "127.0.0.1" || url.host == "localhost")
    }

    /// Fetches fresh evaluations from Cloudflare Workers and caches them to `UserDefaults`.
    @discardableResult
    public func refresh() async -> Bool {
        guard let base = apiBaseURL(), Self.isAllowedOrigin(base) else {
            return false
        }
        let url = base.appending(path: "v1/flags/evaluate")
        let token = await accessToken()
        guard !Task.isCancelled else { return false }
        struct EvalBody: Encodable {
            let distinctId: String
            let installId: String
            let channel: String
            let platform: String
            let appVersion: String
            let osVersion: String
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(appVersion, forHTTPHeaderField: "X-Cmux-Client-Version")
        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let payload = EvalBody(
            distinctId: installID,
            installId: installID,
            channel: channel,
            platform: "macos",
            appVersion: appVersion,
            osVersion: osVersion
        )
        guard let body = try? JSONEncoder().encode(payload) else { return false }
        request.httpBody = body

        do {
            let (data, http) = try await transport.send(request)
            guard !Task.isCancelled else { return false }
            guard (200..<300).contains(http.statusCode) else { return false }
            let decoded = try JSONDecoder().decode(CmuxFeatureFlagsSnapshot.self, from: data)
            guard !Task.isCancelled else { return false }
            snapshot = decoded
            hasLoadedRemote = true
            if let encoded = try? JSONEncoder().encode(decoded) {
                defaults.set(encoded, forKey: cacheKey)
            }
            for hook in onUpdateHooks.values { hook() }
            return true
        } catch {
            return false
        }
    }

    private func recordExposureIfNeeded(key: String, value: CmuxEvaluatedFlag.Value, evaluated: CmuxEvaluatedFlag?) {
        guard telemetryAllowed() else { return }
        guard let base = apiBaseURL(), Self.isAllowedOrigin(base) else { return }
        let dedupeKey = "\(key)|\(evaluated?.revision ?? 0)|\(value)"
        guard reportedExposures.insert(dedupeKey).inserted else { return }

        struct ExposureEntry: Encodable {
            let key: String
            let value: CmuxEvaluatedFlag.Value
            let variant: String?
            let revision: Int
            let reason: String
            let uuid: String
        }
        struct BatchBody: Encodable {
            let distinctId: String
            let installId: String
            let channel: String
            let platform: String
            let appVersion: String
            let exposures: [ExposureEntry]
        }
        var request = URLRequest(url: base.appending(path: "v1/flags/exposures"))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let batch = BatchBody(
            distinctId: installID,
            installId: installID,
            channel: channel,
            platform: "macos",
            appVersion: appVersion,
            exposures: [
                ExposureEntry(
                    key: key,
                    value: value,
                    variant: evaluated?.variant,
                    revision: evaluated?.revision ?? 0,
                    reason: evaluated?.reason ?? "default",
                    uuid: UUID().uuidString.lowercased()
                )
            ]
        )
        guard let body = try? JSONEncoder().encode(batch) else { return }
        request.httpBody = body
        let frozenRequest = request
        let transport = self.transport
        Task.detached(priority: .utility) {
            _ = try? await transport.send(frozenRequest)
        }
    }

    /// Parses `CMUX_FEATURE_FLAGS="flag-a=true,flag-b=false,flag-c=variant-x"`.
    public nonisolated static func parseOverrides(_ raw: String?) -> [String: CmuxEvaluatedFlag.Value] {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [:] }
        var out: [String: CmuxEvaluatedFlag.Value] = [:]
        for part in raw.split(separator: ",") {
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let val = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            switch val.lowercased() {
            case "1", "true", "on", "yes": out[key] = .bool(true)
            case "0", "false", "off", "no": out[key] = .bool(false)
            default: out[key] = .string(val)
            }
        }
        return out
    }

    public nonisolated static func detectChannel(bundleID: String? = Bundle.main.bundleIdentifier) -> String {
        guard let id = bundleID?.lowercased() else { return "dev" }
        if id.contains(".debug") || id.contains(".dev") { return "dev" }
        if id.contains(".nightly") { return "nightly" }
        if id.contains(".rc") { return "rc" }
        return "stable"
    }
}
