public import CmuxNextWakeups
public import Foundation

/// Opt-in side-by-side bridge for the `cmuxd` v2 microkernel daemon (`P-CMUX-18` / `CMUX-2564`).
///
/// Strictly disabled by default so the v1 `cmux-tui` / `acpmux` launch path is untouched.
/// Enable by launching `cmux NEXT.app` with `CMUX_NEXT_DAEMON_V2=1` or `CMUX_DAEMON_V2=1`.
public nonisolated struct CmuxDaemonV2Bridge: Sendable {
    public nonisolated init() {}
    /// Snapshot decoded from `cmuxd-cli --json status` (`daemon.stats`).
    public nonisolated struct StatsSnapshot: Sendable, Equatable, Decodable {
        public struct Counts: Sendable, Equatable, Decodable {
            public let workspaces: Int
            public let panes: Int
            public let tabs: Int
            public let terminals: Int
            public let agents: Int
        }

        public let daemon: String
        public let version: String
        public let protocolVersion: Int
        public let pid: Int
        public let rssBytes: UInt64
        public let uptimeMs: UInt64
        public let eventSeq: UInt64
        public let counts: Counts

        enum CodingKeys: String, CodingKey {
            case daemon, version, pid, counts
            case protocolVersion = "protocol_version"
            case rssBytes = "rss_bytes"
            case uptimeMs = "uptime_ms"
            case eventSeq = "event_seq"
        }
    }

    /// Escape hatch env var to explicitly opt back into legacy v1 (`cmux-tui`/`acpmux`) for A/B comparison.
    public static let v1EscapeHatchKey = "CMUX_NEXT_DAEMON_V1"
    /// Explicit path override for the `cmuxd` v2 microkernel daemon binary.
    public static let v2BinaryOverrideKey = "CMUX_NEXT_DAEMON_V2_BIN"

    /// Returns `true` when the caller explicitly requested legacy v1 via `CMUX_NEXT_DAEMON_V1=1` or `CMUX_DAEMON_V1=1`.
    public static func isV1EscapeHatchEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        for key in [v1EscapeHatchKey, "CMUX_DAEMON_V1"] {
            if let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               raw == "1" || raw == "true" || raw == "yes" || raw == "on" {
                return true
            }
        }
        return false
    }

    /// Returns `true` when `cmuxd` v2 is the primary daemon (default on `feat-cmuxd-v2`; disabled only by `CMUX_NEXT_DAEMON_V1=1`).
    public static func isV2PrimaryEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        !isV1EscapeHatchEnabled(environment: environment)
    }

    /// Returns `true` only when `CMUX_NEXT_DAEMON_V2` or `CMUX_DAEMON_V2` is explicitly opted in.
    public static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        for key in ["CMUX_NEXT_DAEMON_V2", "CMUX_DAEMON_V2"] {
            if let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               raw == "1" || raw == "true" || raw == "yes" || raw == "on" {
                return true
            }
        }
        return false
    }

    /// Resolves the primary `cmuxd` v2 daemon binary from `CMUX_NEXT_DAEMON_V2_BIN` or `Contents/Resources/bin/cmuxd`.
    static func resolveV2Binary(bundle: Bundle, environment: [String: String]) throws -> URL {
        var searched: [String] = []
        let fm = FileManager.default
        if let override = environment[v2BinaryOverrideKey], !override.isEmpty {
            searched.append(override)
            if fm.isExecutableFile(atPath: override) { return URL(fileURLWithPath: override) }
        }
        if let resources = bundle.resourceURL {
            let bundled = resources.appendingPathComponent("bin/cmuxd")
            searched.append(bundled.path)
            if fm.isExecutableFile(atPath: bundled.path) { return bundled }
        }
        throw DaemonError.binaryNotFound(searched: searched)
    }

    /// True when `binary` matches either `Contents/Resources/bin/cmuxd` or `Contents/Resources/bin/cmux-tui`.
    static func isBundledDaemonBinary(_ binary: URL, bundle: Bundle) -> Bool {
        guard let resources = bundle.resourceURL else { return false }
        let resolved = binary.standardizedFileURL.resolvingSymlinksInPath().path
        return ["bin/cmuxd", "bin/cmux-tui"].contains {
            resolved == resources.appendingPathComponent($0).standardizedFileURL.resolvingSymlinksInPath().path
        }
    }

    /// Resolves the `cmuxd` v2 Unix socket path scoped per bundle id (never shares state with other builds).
    public static func socketPath(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let explicit = environment["CMUXD_SOCKET_PATH"], !explicit.isEmpty {
            return explicit
        }
        let scope = Bundle.main.bundleIdentifier ?? "cmux"
        return NSTemporaryDirectory() + "cmuxd-v2-\(scope).sock"
    }

    /// Resolves the `cmuxd` v2 journal state directory scoped per bundle id.
    public static func stateDirectoryPath(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let explicit = environment["CMUXD_STATE_DIR"], !explicit.isEmpty {
            return explicit
        }
        let scope = Bundle.main.bundleIdentifier ?? "cmux"
        return NSTemporaryDirectory() + "cmuxd-v2-\(scope)-state"
    }

    /// Queries a running `cmuxd` v2 instance via `cmuxd-cli --socket <path> --json status`.
    @concurrent public static func probeStats(
        cli: URL,
        socketPath: String,
        timeout: Duration = .seconds(3)
    ) async -> StatsSnapshot? {
        guard let result = await BundledCLIRun.run(
            cli,
            ["--socket", socketPath, "--json", "status"],
            timeout: timeout
        ), result.status == 0 else {
            return nil
        }
        return try? JSONDecoder().decode(StatsSnapshot.self, from: result.stdout)
    }

    /// Ensures the bundled `cmuxd` v2 daemon is running side-by-side when opted in.
    /// Never blocks the main actor and never throws into the v1 app boot path.
    public static func startSideBySideIfEnabled(
        resources: URL?,
        work: BackgroundWork,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard isV1EscapeHatchEnabled(environment: environment), isEnabled(environment: environment) else { return }
        let sock = socketPath(environment: environment)
        let stateDir = stateDirectoryPath(environment: environment)
        let daemonBin = BundledExecutable.cmuxd(resources: resources, work: work, environment: environment)
        let cliBin = BundledExecutable.cmuxdCLI(resources: resources, work: work, environment: environment)

        // task-owner: one-shot opt-in side-by-side probe only active when CMUX_NEXT_DAEMON_V1=1 && CMUX_NEXT_DAEMON_V2=1
        Task.detached(priority: .utility) {
            guard let cliURL = await cliBin.resolve() else { return }
            if await probeStats(cli: cliURL, socketPath: sock) != nil {
                return
            }
            guard let daemonURL = await daemonBin.resolve() else { return }
            let proc = Process()
            proc.executableURL = daemonURL
            proc.arguments = ["--socket", sock, "--state-dir", stateDir]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
        }
    }
}
