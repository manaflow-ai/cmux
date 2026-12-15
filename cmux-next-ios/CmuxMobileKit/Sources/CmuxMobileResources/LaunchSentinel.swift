import CmuxTelemetryUplink
import Foundation

/// What this launch is, to tell the next launch whether the app was updated underneath it.
public struct RunIdentity: Sendable, Equatable, Codable {
    public var build: String
    public var version: String
    /// The OS build string; only compared, never sent.
    public var osVersion: String

    public init(build: String, version: String, osVersion: String) {
        self.build = build
        self.version = version
        self.osVersion = osVersion
    }
}

/// The sentinel file: written at launch, refreshed while the app runs, read by the next launch.
public struct SentinelState: Sendable, Equatable, Codable {
    public var launchedAt: Date
    /// The last time the app wrote it: a foreground tick, a transition, or the launch itself.
    public var lastBeat: Date
    /// Whether the app was in the foreground (visible, or launching to be) at `lastBeat`.
    public var foreground: Bool
    /// `applicationWillTerminate` ran. The only mark of a clean end.
    public var terminated: Bool
    public var identity: RunIdentity

    public init(launchedAt: Date, lastBeat: Date, foreground: Bool, terminated: Bool = false, identity: RunIdentity) {
        self.launchedAt = launchedAt
        self.lastBeat = lastBeat
        self.foreground = foreground
        self.terminated = terminated
        self.identity = identity
    }
}

/// How the run before this one ended, as the sentinel read it.
public struct PreviousRun: Sendable, Equatable {
    public var reason: AppExitReason
    public var wasForeground: Bool
    /// Launch to the last time the app was known to be alive (the last foreground tick or transition).
    public var runtimeS: Int
    public var build: String
    public var version: String

    /// The `app_exit` record, `source: sentinel`.
    public func record(at date: Date) -> TelemetryRecord {
        var fields: [String: TelemetryRecord.Field] = [
            "reason": reason.field,
            "source": .code("sentinel"),
            "was_foreground": .flag(wasForeground),
            "runtime_s": .number(Double(runtimeS)),
        ]
        if let build = Self.versionCode(build) { fields["prev_build"] = build }
        if let version = Self.versionCode(version) { fields["prev_version"] = version }
        return TelemetryRecord(kind: .appExit, at: date, fields: fields)
    }

    /// A build or version as one snake_case word (`1.2.0` is `1_2_0`); nil when empty.
    static func versionCode(_ raw: String) -> TelemetryRecord.Field? {
        let word = raw.lowercased().map { $0 == "." || $0 == "+" ? "_" : String($0) }.joined()
        return word.isEmpty ? nil : TelemetryRecord.Field.safeCode(word)
    }
}

/// The unclean-exit sentinel.
///
/// iOS rarely tells an app it is ending: a suspended app is killed with no callback, whether the
/// person swiped it away or the system needed its memory. So "clean" is only the one signal the
/// app gets (`applicationWillTerminate`). Everything else is read from where the app last was:
///
/// | Previous run | Reason | `was_foreground` |
/// |---|---|---|
/// | `willTerminate` ran | `clean` | where it was |
/// | the build or version changed | `app_update` | where it was |
/// | the OS build changed | `os_update` | where it was |
/// | none of those | `unknown_unclean` | foreground: died on screen (Sentry has the crash, MetricKit the reason later); background: killed while suspended, expected |
///
/// A `unknown_unclean` with `was_foreground: false` is the common case and not a defect: read
/// crashes and out-of-memory from `was_foreground: true`, and from Sentry.
@MainActor
public final class LaunchSentinel {
    static let storeKey = "launch-sentinel"

    private let store: any ResourceStateStore
    private var state: SentinelState?

    public init(store: any ResourceStateStore) {
        self.store = store
    }

    /// Reads the previous run's sentinel, then writes this launch's. Returns how the previous run
    /// ended; nil on a first launch. `foreground` is whether this launch is to the screen (a
    /// background launch, a push or prewarm, is not).
    public func begin(identity: RunIdentity, now: Date, foreground: Bool) -> PreviousRun? {
        let previous = store.load(SentinelState.self, key: Self.storeKey)
        let current = SentinelState(launchedAt: now, lastBeat: now, foreground: foreground, identity: identity)
        state = current
        store.save(current, key: Self.storeKey)
        return Self.classify(previous: previous, current: identity)
    }

    /// The app is alive: refresh the sentinel. Called on each foreground tick and each transition.
    public func beat(now: Date, foreground: Bool) {
        guard var current = state else { return }
        current.lastBeat = max(now, current.launchedAt)
        current.foreground = foreground
        state = current
        store.save(current, key: Self.storeKey)
    }

    /// `applicationWillTerminate`: the one clean end. `foreground` is where the app was when it came.
    public func willTerminate(now: Date, foreground: Bool) {
        guard var current = state else { return }
        current.lastBeat = max(now, current.launchedAt)
        current.foreground = foreground
        current.terminated = true
        state = current
        store.save(current, key: Self.storeKey)
    }

    /// The state machine, pure.
    nonisolated public static func classify(previous: SentinelState?, current: RunIdentity) -> PreviousRun? {
        guard let previous else { return nil }
        let reason: AppExitReason
        if previous.terminated {
            reason = .clean
        } else if previous.identity.build != current.build || previous.identity.version != current.version {
            reason = .appUpdate
        } else if previous.identity.osVersion != current.osVersion {
            reason = .osUpdate
        } else {
            reason = .unknownUnclean
        }
        return PreviousRun(
            reason: reason,
            wasForeground: previous.foreground,
            runtimeS: Int(max(0, previous.lastBeat.timeIntervalSince(previous.launchedAt)).rounded()),
            build: previous.identity.build,
            version: previous.identity.version
        )
    }
}
