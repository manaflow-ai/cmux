import CmuxNextCompat
public import CmuxNextSettings
import Darwin
public import Foundation

/// `app.doctor` (`cmux doctor`, every build): the app's facts a health report needs that no other
/// every-build method serves, read-only (Leo, 2026-11-30: "have good tools (hell even have cmux doctor
/// or some shit) output useful logs and timing measurements and be able to see where our frames and
/// cpu/ram go"). The build and its commit, how much the app holds open (windows, workspaces, chats,
/// machines, terminals, pages) and the hit and miss counts of caches that already count them. The
/// CLI joins it with `app.hangs`, `perf.counters` and the processes' CPU and RAM (Rust).
///
/// Numbers and code names only: no title, path, URL, cwd, chat or terminal contents, or token.
/// It runs on the main actor (the caches it reads live there; a stalled app answers `app.hangs`).
///
/// ```json
/// {"schema": 1, "pid": 4242, "uptime_s": 3600.5,
///  "build": {"version": "0.9", "build": "123", "commit": "6df58a3", "channel": "nightly", "bundle_id": "com.cmuxterm.app.nightly"},
///  "counts": {"windows": 1, "workspaces": 3, "chats": 2, "machines": 1, "terminals": 4, "pages": 1},
///  "caches": [{"name": "cef.clip", "hits": 90, "misses": 10}]}
/// ```
public struct AppDoctorControl: Sendable {
    /// The control method (`APP_DOCTOR_METHOD` in cmux-tui; a test holds the two equal).
    public static let method = "app.doctor"
    /// The reply's shape; bumped when a key changes meaning.
    public static let schema = 1

    /// One cache's counters since launch. `entries` is nil when the cache does not count them.
    public struct Cache: Sendable, Equatable {
        public var name: String
        public var hits: Int
        public var misses: Int
        public var entries: Int?

        public init(name: String, hits: Int, misses: Int, entries: Int? = nil) {
            self.name = name
            self.hits = hits
            self.misses = misses
            self.entries = entries
        }
    }

    /// The build facts `system.identify` does not carry: the commit and channel.
    public struct Build: Sendable, Equatable {
        public var commit: String?
        public var channel: String?

        public init(commit: String?, channel: String?) {
            self.commit = commit
            self.channel = channel
        }

        /// `CMUXCommit` from `bundle`'s Info.plist and its ``BuildIdentity`` kind.
        public init(bundle: Bundle) {
            let commit = (bundle.infoDictionary?["CMUXCommit"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            self.init(commit: commit, channel: BuildIdentity(bundle: bundle).kind.rawValue)
        }
    }

    let build: Build
    let caches: @MainActor @Sendable () -> [Cache]
    let processStart: @Sendable () -> Date?

    /// `caches`: the counters of caches that count hits and misses (read on the main actor).
    public init(build: Build, caches: @escaping @MainActor @Sendable () -> [Cache] = { [] },
                processStart: @escaping @Sendable () -> Date? = { AppDoctorControl.processStartDate(getpid()) }) {
        self.build = build
        self.caches = caches
        self.processStart = processStart
    }

    /// The method for `router` (its identity names the version, build and pid).
    public func method(identity: ControlIdentity) -> ControlMethod {
        .mainActor(Self.method) { [self] call in .value(reply(identity: identity, topology: call.snapshot.topology, now: Date())) }
    }

    /// The reply for `topology` as of `now`.
    @MainActor func reply(identity: ControlIdentity, topology: ControlTopology, now: Date) -> JSONValue {
        var build: [String: JSONValue] = ["version": .string(identity.version), "build": .string(identity.build)]
        if let commit = self.build.commit { build["commit"] = .string(commit) }
        if let channel = self.build.channel { build["channel"] = .string(channel) }
        if let bundleID = identity.bundleID { build["bundle_id"] = .string(bundleID) }
        var object: [String: JSONValue] = [
            "schema": JSONValue(Self.schema),
            "pid": JSONValue(Int(truncatingIfNeeded: identity.processID)),
            "build": .object(build),
            "caches": .array(caches().map(Self.json)),
        ]
        if let counts = Self.counts(topology) { object["counts"] = counts }
        if let start = processStart() { object["uptime_s"] = .number(max(0, now.timeIntervalSince(start))) }
        return .object(object)
    }

    /// What the app holds open; nil before the topology loaded (unknown, not zero).
    static func counts(_ topology: ControlTopology) -> JSONValue? {
        guard topology.isLoaded else { return nil }
        var terminals = 0, pages = 0, chats = 0
        for workspace in topology.workspaces {
            for screen in workspace.screens {
                for pane in screen.panes {
                    for tab in pane.tabs {
                        if tab.agentSessionID != nil { chats += 1 } else if tab.kind == "browser" { pages += 1 } else if tab.kind == "terminal" { terminals += 1 }
                    }
                }
            }
        }
        let machines = Set(topology.sessions.map(\.machineID)).count
        return [
            "windows": JSONValue(topology.windows.count),
            "workspaces": JSONValue(topology.workspaces.count),
            "chats": JSONValue(chats),
            "machines": JSONValue(max(machines, 1)),
            "terminals": JSONValue(terminals),
            "pages": JSONValue(pages),
        ]
    }

    static func json(_ cache: Cache) -> JSONValue {
        var object: [String: JSONValue] = ["name": .string(cache.name), "hits": JSONValue(cache.hits), "misses": JSONValue(cache.misses)]
        if let entries = cache.entries { object["entries"] = JSONValue(entries) }
        return .object(object)
    }

    /// When process `pid` started (`kinfo_proc.p_starttime`), or nil when unread.
    public static func processStartDate(_ pid: pid_t) -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1e6)
    }
}
