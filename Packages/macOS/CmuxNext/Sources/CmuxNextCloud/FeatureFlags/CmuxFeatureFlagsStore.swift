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

    @ObservationIgnored let apiBaseURL: @MainActor () -> URL?
    @ObservationIgnored let accessToken: (@MainActor () async -> String?)?
    @ObservationIgnored let telemetryAllowed: @MainActor () -> Bool
    @ObservationIgnored let crashInstallID: String?
    @ObservationIgnored let commit: String?
    @ObservationIgnored let channel: String
    @ObservationIgnored let appVersion: String
    @ObservationIgnored private let osVersion: String
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let cacheKey: String
    @ObservationIgnored let installID: String
    /// `CMUX_FEATURE_FLAGS`, read at init.
    @ObservationIgnored let environmentOverrides: [String: CmuxEvaluatedFlag.Value]
    #if DEBUG
    /// A Debug compile only: Debug Settings > Dev Knobs' Flag Overrides (`flags.overrides`), above
    /// `CMUX_FEATURE_FLAGS`. A change tells the update hooks, as a fresh remote snapshot does.
    public var devOverrides: [String: Bool] = [:] {
        didSet {
            guard devOverrides != oldValue else { return }
            for hook in onUpdateHooks.values { hook() }
        }
    }

    /// The overrides every read honors: `CMUX_FEATURE_FLAGS`, then the dev knobs' on top.
    var localOverrides: [String: CmuxEvaluatedFlag.Value] {
        guard !devOverrides.isEmpty else { return environmentOverrides }
        return environmentOverrides.merging(devOverrides.mapValues { .bool($0) }) { _, dev in dev }
    }
    #else
    /// The overrides every read honors: `CMUX_FEATURE_FLAGS`.
    var localOverrides: [String: CmuxEvaluatedFlag.Value] { environmentOverrides }
    #endif
    @ObservationIgnored let transport: CmuxFeatureFlagsTransport
    @ObservationIgnored private var reportedExposures: Set<String> = []
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var lastRefreshStartedUptime: TimeInterval?
    @ObservationIgnored private var onUpdateHooks: [UUID: @MainActor () -> Void] = [:]

    public init(
        apiBaseURL: @escaping @MainActor () -> URL?,
        accessToken: (@MainActor () async -> String?)? = nil,
        telemetryAllowed: @escaping @MainActor () -> Bool = { false },
        crashInstallID: String? = nil,
        commit: String? = nil,
        channel: String = CmuxFeatureFlagsStore.detectChannel(),
        appVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0",
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        transport: CmuxFeatureFlagsTransport = .unavailable
    ) {
        self.apiBaseURL = apiBaseURL
        self.accessToken = accessToken
        self.telemetryAllowed = telemetryAllowed
        self.crashInstallID = crashInstallID
        self.commit = commit.map { String($0.prefix(12)) }
        self.channel = channel
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.defaults = defaults
        self.cacheKey = Self.cacheDefaultsKeyPrefix + channel
        self.transport = transport
        self.environmentOverrides = Self.parseOverrides(environment[Self.envOverrideKey])

        if let existing = defaults.string(forKey: Self.installIDDefaultsKey), !existing.isEmpty {
            self.installID = existing
        } else {
            let fresh = "inst_\(UUID().uuidString.lowercased())"
            defaults.set(fresh, forKey: Self.installIDDefaultsKey)
            self.installID = fresh
        }

        if let data = defaults.data(forKey: cacheKey),
           let cached = CmuxFeatureFlagsWire.decodeSnapshot(data) {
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

    /// Whether a release gate (``CmuxFeatureFlag/releaseGates``) is open, without an exposure. Dev builds keep every
    /// gate open so local work and UI tests still reach Cloud, Particle and pricing; nightly, rc and stable follow
    /// the server, closed until it says otherwise. `CMUX_FEATURE_FLAGS` wins in every build.
    public func released(_ flag: CmuxFeatureFlag) -> Bool {
        if let override = localOverrides[flag.key]?.boolValue { return override }
        if channel == "dev" { return true }
        return snapshot.flags[flag.key]?.value.boolValue ?? flag.defaultBool
    }

    /// Every release gate by its page key (`cloudRelease`), each explicitly `true` or `false`.
    public func releaseGateValues() -> [String: Bool] {
        Dictionary(uniqueKeysWithValues: CmuxFeatureFlag.releaseGates.map { ($0.pageKey, released($0.flag)) })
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

    /// Reads a string/multivariate flag without emitting an exposure event (e.g. for state hydration before a screen is reached).
    public func peekString(_ flag: CmuxFeatureFlag) -> String? {
        if let override = localOverrides[flag.key]?.stringValue {
            return override
        }
        let evaluated = snapshot.flags[flag.key]
        return evaluated?.value.stringValue ?? evaluated?.variant ?? flag.defaultString
    }

    /// Evaluates a string/multivariate flag and emits a lazy deduped exposure once remote or cached flag data is present.
    public func string(_ flag: CmuxFeatureFlag) -> String? {
        if let override = localOverrides[flag.key]?.stringValue {
            return override
        }
        let evaluated = snapshot.flags[flag.key]
        let value = evaluated?.value.stringValue ?? evaluated?.variant ?? flag.defaultString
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
        lastRefreshStartedUptime = ProcessInfo.processInfo.systemUptime
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            await self?.refresh()
        }
    }

    /// Refreshes in the background if no refresh has started within `minInterval` seconds (monotonic clock).
    public func refreshIfStale(minInterval: TimeInterval = 15) {
        if let last = lastRefreshStartedUptime, ProcessInfo.processInfo.systemUptime - last < minInterval {
            return
        }
        refreshInBackground()
    }

    func allowedAPIBaseURL() -> URL? {
        guard let base = apiBaseURL(), Self.isAllowedOrigin(base) else { return nil }
        return base
    }

    private static func isAllowedOrigin(_ url: URL) -> Bool {
        if url.scheme == "https" { return true }
        return url.scheme == "http" && (url.host == "127.0.0.1" || url.host == "localhost")
    }

    /// Fetches fresh evaluations from Cloudflare Workers and caches them to `UserDefaults`.
    @discardableResult
    public func refresh() async -> Bool {
        lastRefreshStartedUptime = ProcessInfo.processInfo.systemUptime
        guard let base = allowedAPIBaseURL() else {
            return false
        }
        let token = await accessToken?()
        guard !Task.isCancelled else { return false }
        let payload = CmuxFeatureFlagsWire.EvalPayload(
            distinctId: installID,
            installId: installID,
            crashInstallId: telemetryAllowed() ? crashInstallID : nil,
            commit: commit,
            channel: channel,
            platform: "macos",
            appVersion: appVersion,
            osVersion: osVersion
        )
        let transport = self.transport
        let fetched = await Task.detached(priority: .utility) {
            await CmuxFeatureFlagsWire.fetchSnapshot(base: base, token: token, payload: payload, transport: transport)
        }.value
        guard !Task.isCancelled, let fetched else { return false }
        snapshot = fetched.snapshot
        hasLoadedRemote = true
        if let encoded = fetched.encoded {
            defaults.set(encoded, forKey: cacheKey)
        }
        for hook in onUpdateHooks.values { hook() }
        return true
    }

    private func recordExposureIfNeeded(key: String, value: CmuxEvaluatedFlag.Value, evaluated: CmuxEvaluatedFlag?) {
        guard telemetryAllowed() else { return }
        guard let base = allowedAPIBaseURL() else { return }
        let dedupeKey = "\(key)|\(evaluated?.revision ?? 0)|\(value)"
        guard reportedExposures.insert(dedupeKey).inserted else { return }

        let batch = CmuxFeatureFlagsWire.ExposureBatch(
            distinctId: installID,
            installId: installID,
            crashInstallId: crashInstallID,
            commit: commit,
            channel: channel,
            platform: "macos",
            appVersion: appVersion,
            flags: effectiveFlagValues(),
            exposures: [
                CmuxFeatureFlagsWire.ExposureEntry(
                    key: key,
                    value: value,
                    variant: evaluated?.variant,
                    revision: evaluated?.revision ?? 0,
                    reason: evaluated?.reason ?? "default",
                    uuid: UUID().uuidString.lowercased()
                )
            ]
        )
        let accessToken = self.accessToken
        let transport = self.transport
        // task-owner: fire-and-forget exposure post with 5s timeout; no cancellation handle needed.
        Task {
            let token = await accessToken?()
            await Task.detached(priority: .utility) {
                await CmuxFeatureFlagsWire.sendExposure(base: base, token: token, batch: batch, transport: transport)
            }.value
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
