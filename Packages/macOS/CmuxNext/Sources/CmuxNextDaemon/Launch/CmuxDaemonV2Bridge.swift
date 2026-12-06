public import CmuxNextWakeups
public import Foundation

/// Opt-in side-by-side bridge for the `cmuxd` v2 microkernel daemon (`P-CMUX-18` / `CMUX-2564`).
///
/// Strictly disabled by default so the v1 `cmux-tui` / `acpmux` launch path is untouched.
/// Enable by launching `cmux NEXT.app` with `CMUX_NEXT_DAEMON_V2=1` or `CMUX_DAEMON_V2=1`.
public nonisolated struct CmuxDaemonV2Bridge: Sendable {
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

    /// Resolves the `cmuxd` v2 Unix socket path (separate from the v1 daemon socket for safe coexistence).
    public static func socketPath(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let explicit = environment["CMUXD_SOCKET_PATH"], !explicit.isEmpty {
            return explicit
        }
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return appSupport.appendingPathComponent("cmux/cmuxd-v2.sock").path
        }
        return NSTemporaryDirectory() + "cmuxd-v2.sock"
    }

    /// Resolves the `cmuxd` v2 journal state directory.
    public static func stateDirectoryPath(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let explicit = environment["CMUXD_STATE_DIR"], !explicit.isEmpty {
            return explicit
        }
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return appSupport.appendingPathComponent("cmux/cmuxd-v2-state").path
        }
        return NSTemporaryDirectory() + "cmuxd-v2-state"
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
