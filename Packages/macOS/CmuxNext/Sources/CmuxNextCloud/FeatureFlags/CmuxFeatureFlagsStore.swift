public import Foundation
public import Observation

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
