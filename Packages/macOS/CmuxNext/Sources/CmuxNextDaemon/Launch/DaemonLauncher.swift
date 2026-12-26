public import Foundation
import os
import CmuxNextCompat

/// Locates the bundled cmux-tui binary and runs `cmux-tui --session <S>
/// --json server ensure`, which returns a running owner or spawns a detached
/// (`setsid`) one that survives app quit.
///
/// Isolation: one session and `CMUX_TUI_STATE_DIR` per build
/// (``BuildIdentity/appSession``, per-build isolation S3): release keeps `cmux-app`
/// and cmux-tui's default root, a channel or reload.sh DEV build keeps
/// `cmux-app-<channel or tag>`, every other build (the untagged DEV build too)
/// has `cmux-app--<key hash>`. `run_ensure` does not
/// forward `--state`, so the env var is the only way the owner sees it.
public struct DaemonLauncher: Sendable {
    public struct Configuration: Sendable, Hashable {
        public var binary: URL
        public var session: String
        /// Nil keeps cmux-tui's default state root for the session.
        public var stateDirectory: URL?
        /// Optional daemon config file (`CMUX_TUI_CONFIG`).
        public var configFile: URL?
        /// Stable per-user TMPDIR. A different socket root would miss the owner
        /// and start a second daemon that cannot acquire the session lock.
        public var runtimeBase: URL
        /// Grace for reopening closed tabs before the owner reaps orphan terminals.
        /// Running owners retain their initial value. Kept terminals are exempt.
        public var terminalReapGraceSeconds: UInt32
        /// Last working socket. Only the first attempt can skip owner discovery.
        public var rememberedSocket: String?
        /// The app's install key (P8 3b-2): handed on stdin to an owner that
        /// `ensure` spawns, and proved by `client-hello` on each connection.
        public var installKey: FrontendInstallKey?
        /// True when `binary` is the app bundle's own `bin/cmux-tui`, built from this tree. That build always accepts
        /// `--terminal-reap-grace-seconds` (since c40e1186701d), so the launcher passes it without the `--help` probe,
        /// which can time out on a loaded machine and start an owner that never reaps. An external binary
        /// (`CMUX_NEXT_TUI_BIN`) is still probed, and never gets `webSocketPageOrigins` (``pageListenerArguments(_:)``).
        public var binaryIsBundled: Bool
        /// A copy launched beside the instance holding the app lock may only attach.
        public var attachOnly = false
        public var webSocketPageOrigins: [String] // the page origins the owner's loopback WebSocket admits; empty: no listener
        /// `server ensure --exit-with-pid`: an owner `ensure` spawns ends its terminals and stops when this process
        /// exits. For test harnesses (`getpid()`), so a crashed or cancelled run leaves no owner behind; the app
        /// never sets it, because its owner outlives the app. Needs a same-tree cmux-tui (older ones refuse it).
        public var exitWithProcess: Int32?

        public init(binary: URL, session: String, stateDirectory: URL? = nil, configFile: URL? = nil,
                    runtimeBase: URL = DaemonLauncher.userTemporaryDirectory(),
                    terminalReapGraceSeconds: UInt32 = 30, rememberedSocket: String? = nil,
                    installKey: FrontendInstallKey? = nil, binaryIsBundled: Bool = false, webSocketPageOrigins: [String] = [],
                    exitWithProcess: Int32? = nil) {
            self.binary = binary
            self.exitWithProcess = exitWithProcess
            self.binaryIsBundled = binaryIsBundled
            self.webSocketPageOrigins = webSocketPageOrigins
            self.session = session
            self.stateDirectory = stateDirectory
            self.configFile = configFile
            self.runtimeBase = runtimeBase
            self.terminalReapGraceSeconds = terminalReapGraceSeconds
            self.rememberedSocket = rememberedSocket
            self.installKey = installKey
        }
    }

    /// `server ensure --json` output.
    public struct EnsureResult: Sendable, Hashable, Decodable {
        /// Running for reuse, started, restarted or replaced for a new owner.
        public var status: String
        public var session: String
        public var socket: String
        public var pid: Int32
        public var generation: DaemonGeneration
        public var message: String?

        public var endpoint: DaemonEndpoint {
            DaemonEndpoint(socketPath: socket, pid: pid, generation: generation)
        }
    }

    /// `server ensure --json` error output on stderr.
    struct EnsureFailure: Decodable {
        var code: String
        var message: String?
    }

    /// Environment variable that overrides the bundled binary (dev builds).
    public static let binaryOverrideKey = "CMUX_NEXT_TUI_BIN"

    public let configuration: Configuration
    /// App health's sink for each ensure's facts (``DaemonHealthSink``); nil: not reported.
    public var health: DaemonHealthSink?
    /// Only the first connection may skip ensure and reuse a remembered socket.
    private let rememberedSocket: RememberedSocket
    /// Version handoff state (`handOffIfStale`).
    let handoff: DaemonHandoffState
    /// How the last endpoint `ensure` ended: the gate of Restart cmux-tui (DaemonLauncher+Replace).
    public let ensureOutcome = EnsureOutcome()
    let clock: any Clock<Duration>
    private let ensureTimeout: Duration
    /// Only binaries without restore progress need a hard cap. Bundled owners
    /// enforce a two-minute silence limit while allowing longer active restores.
    static let ensureRestoreCap: Duration = .seconds(150)
    private let environmentProvider: @Sendable () async -> [String: String]
    private var ownerStarted: (@Sendable (EnsureResult) async -> Void)?

    public init(
        configuration: Configuration,
        environment: @escaping @Sendable () async -> [String: String],
        ensureTimeout: Duration = .seconds(20),
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.configuration = configuration
        handoff = DaemonHandoffState(enabled: !configuration.attachOnly)
        rememberedSocket = RememberedSocket(configuration.rememberedSocket)
        self.environmentProvider = environment
        self.ensureTimeout = ensureTimeout
        self.clock = clock
    }

    /// The launcher of a Chief home's conversation owner
    /// (plans/cmux-next/home-state-ownership.md): session `session` with its
    /// state in `stateDirectory`, shared by every build of one account. It
    /// spawns no terminals, so `server ensure` gets the process environment
    /// without any app or terminal identity, and it is never handed off to a
    /// connecting build's binary for being another build; only once an update
    /// deleted its executable (`ChiefConversationOwner.restartIfReplaced`).
    ///
    /// `ownerEnvironment`, when given, replaces `processEnvironment` as the base of the owner's
    /// environment. It runs before checking for an existing owner, never here. The Chief's
    /// (`ChiefConversationOwner.ownerEnvironment`) checks the acpmux executable's signature, a
    /// read of the whole file that held the main thread 2.86 s at launch.
    public static func forChief(
        session: String,
        stateDirectory: URL,
        bundle: Bundle = .main,
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        ownerStarted: (@Sendable (EnsureResult) async -> Void)? = nil,
        ownerEnvironment: (@Sendable () async -> [String: String])? = nil
    ) throws -> DaemonLauncher {
        let binary = try resolveBinary(bundle: bundle, environment: processEnvironment)
        // An unsigned (DEV) build proves it is the app to an owner it started with this home's
        // install key, as with its own daemon: the owner then takes its origin.confirmation.issue
        // (a Home page's Chief create on the person's gesture). A signed build proves it by its
        // code signature and gets no key.
        let installKey = FrontendInstallKeyStores.forApp(stateDirectory: stateDirectory)?.loadOrCreate()
        let configuration = Configuration(binary: binary, session: session, stateDirectory: stateDirectory,
                                          installKey: installKey, binaryIsBundled: isBundledBinary(binary, bundle: bundle))
        let bundleURL = bundle.bundleURL, bundleIdentifier = bundle.bundleIdentifier
        let launchEnvironment = DaemonLaunchEnvironment(base: processEnvironment)
        let filesHost: @Sendable () -> [String: String] = {
            launchEnvironment.filesHostEnvironment(bundleURL: bundleURL, bundleIdentifier: bundleIdentifier)
        }
        var launcher: DaemonLauncher
        if let ownerEnvironment {
            launcher = DaemonLauncher(configuration: configuration, environment: {
                let owner = await ownerEnvironment()
                var environment = chiefEnvironment(owner)
                // The app replaces or removes this key in its owner provider.
                // Never opt in from the raw process environment on the other path.
                let tunables = "CMUX_NEXT_DEBUG_TUNABLES_FILE"
                if let path = owner[tunables], path.hasPrefix("/") {
                    environment[tunables] = path
                }
                return environment.merging(filesHost()) { _, host in host }
            })
        } else {
            let environment = launchEnvironment.chief()
            launcher = DaemonLauncher(configuration: configuration, environment: { environment.merging(filesHost()) { _, host in host } })
        }
        launcher.ownerStarted = ownerStarted
        return launcher
    }

    /// The Chief owner receives the account and build settings it needs,
    /// without inheriting the terminal or workspace of its caller.
    public static func chiefEnvironment(_ base: [String: String]) -> [String: String] {
        DaemonLaunchEnvironment(base: base).chief()
    }

    // MARK: - Ensure

    /// Environment for `server ensure`: the provider's, plus the state
    /// directory, config file and a fixed runtime base.
    func ensureEnvironment() async -> [String: String] {
        var environment = await environmentProvider()
        // This authority is only for the app launcher's ensure call. The
        // daemon strips it before spawning the detached owner, so terminals
        // cannot later switch a shared owner back to their own backend.
        if environment["CMUX_NEXT_CLOUD_RUNTIME"] == "1" {
            environment["CMUX_NEXT_CLOUD_LAUNCHER"] = "1"
        }
        if let stateDirectory = configuration.stateDirectory { environment["CMUX_TUI_STATE_DIR"] = stateDirectory.path }
        if let configFile = configuration.configFile { environment["CMUX_TUI_CONFIG"] = configFile.path }
        // XDG_RUNTIME_DIR would win over TMPDIR in cmux-tui's socket lookup.
        environment["XDG_RUNTIME_DIR"] = nil
        environment["TMPDIR"] = configuration.runtimeBase.path
        Self.applyRuntimeScope(to: &environment)
        return environment
    }

    /// `CMUX_TUI_RUNTIME_SCOPE`: the owner's socket directory is scoped by this app's HOME when it is not the
    /// account's own, so an app on another HOME (a fresh-HOME launch check, an isolated profile) starts and
    /// reaches its own owner and never the one of another app of the same user. The usual single app has no
    /// scope, so its socket keeps the path it always had. Always set or cleared, never inherited.
    static func applyRuntimeScope(to environment: inout [String: String]) {
        environment["CMUX_TUI_RUNTIME_SCOPE"] = DaemonLaunchRules.runtimeScope(home: environment["HOME"])
    }

    /// Returns the live endpoint: a running owner from `server status`
    /// (no login environment needed, about 50 ms), else `server ensure`,
    /// which spawns one with the provider's environment. The app's provider
    /// (`appEnvironment`) never waits for the login shell.
    @concurrent public func ensure() async throws -> EnsureResult {
        try await ensure(takingOverFrom: nil)
    }

    /// `ensure`, or with `takingOverFrom` a new owner that takes the session over warm from that
    /// running owner (`--take-over-from`, RFD 0082 path 4): never the running owner as the answer.
    @concurrent func ensure(takingOverFrom takeOver: DaemonIdentity?) async throws -> EnsureResult {
        if configuration.attachOnly {
            guard takeOver == nil, let running = await runningOwner() else { throw DaemonError.notConnected }
            return running
        }
        if let stateDirectory = configuration.stateDirectory {
            try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        // A NEXT app launch is authoritative for backend selection. Skip the
        // status fast path so `server ensure` can replace a daemon left alive
        // by the previous app launch; terminal processes never receive the
        // one-shot launcher marker.
        let environment = await ensureEnvironment()
        if takeOver == nil, environment["CMUX_NEXT_CLOUD_LAUNCHER"] != "1",
           let running = await runningOwner() {
            health?.note(.ready(pid: running.pid))
            DaemonLaunchTimings.shared.mark(DaemonLaunchTimings.reused)
            return running
        }
        async let reapGrace = supportsReapGrace()
        // The bundled binary reports restore progress (`--restore-progress`): the app
        // then waits while the owner restores, with no fixed cap, and gives up
        // only when the progress lines stop for `ensureTimeout` (cx-n3bs). The
        // daemon itself ends the wait once the owner stops working. A fixed cap
        // killed every owner of a 59 GB registry partway through its restore
        // (2026-11-08). An external binary may lack the option; the cap bounds it.
        let progress = configuration.binaryIsBundled
        let arguments = Self.ensureArguments(configuration, reapGrace: await reapGrace, progress: progress,
                                             takeOverFrom: takeOver.map { "\($0.pid):\($0.generation.rawValue)" })
        let reports = progress ? ensureOutcome.restoreReporter() : nil
        defer { reports?.end() }
        DaemonLaunchTimings.shared.mark("daemon.ensure_start")
        defer { DaemonLaunchTimings.shared.mark("daemon.ensure_end") }
        // App health reads each ensure (read-only; nothing here changes what the launcher does). The
        // start counts from the first restore progress, so probing a wedged owner is no start.
        let note = health.map(EnsureProgressNote.init)
        do {
            let result = try await ProcessRunner.run(
                executable: configuration.binary,
                arguments: arguments,
                environment: environment,
                stdin: configuration.installKey?.payload,
                timeout: progress ? nil : max(ensureTimeout, Self.ensureRestoreCap),
                progressIdle: progress ? ensureTimeout : nil,
                // App health counts stdout restore lines, not stderr: a refused replace's JSON error is no start.
                stdoutLine: reports.map { r in { @Sendable line in r.line(line); note?.progressed() } },
                clock: clock
            )
            let ensured = try Self.parseEnsure(result)
            note?.end(.ready(pid: ensured.pid))
            // A competing ensure can win after the status probe. Only
            // record the environment when this ensure started the owner.
            let spawned = ["started", "restarted", "replaced"].contains(ensured.status)
            if spawned { await ownerStarted?(ensured) }
            DaemonLaunchTimings.shared.mark(spawned ? DaemonLaunchTimings.spawned : DaemonLaunchTimings.reused)
            return ensured
        } catch {
            note?.end(.exited)
            throw error
        }
    }

    /// The `server ensure` command line for `configuration`. `reapGrace`
    /// says whether the binary accepts `--terminal-reap-grace-seconds`
    /// (``supportsReapGrace()``); a client without it refuses the option.
    static func ensureArguments(_ configuration: Configuration, reapGrace: Bool = true,
                                progress: Bool = false, takeOverFrom: String? = nil) -> [String] {
        ["--session", configuration.session, "--json", "server", "ensure"]
            + (reapGrace ? ["--terminal-reap-grace-seconds", String(configuration.terminalReapGraceSeconds)] : [])
            + (configuration.installKey == nil ? [] : ["--install-key-stdin"])
            + (configuration.exitWithProcess.map { ["--exit-with-pid", String($0)] } ?? [])
            + (progress ? ["--restore-progress"] : []) + pageListenerArguments(configuration)
            + (takeOverFrom.map { ["--take-over-from", $0] } ?? [])
    }

    /// `server status`: the running owner, or nil when none runs (or the
    /// probe fails; `server ensure` then decides). It needs only the socket
    /// location (`TMPDIR`) and the state directory, never the login env.
    @concurrent func runningOwner() async -> EnsureResult? {
        var environment = ProcessInfo.processInfo.environment
        if let stateDirectory = configuration.stateDirectory { environment["CMUX_TUI_STATE_DIR"] = stateDirectory.path }
        if let configFile = configuration.configFile { environment["CMUX_TUI_CONFIG"] = configFile.path }
        environment["XDG_RUNTIME_DIR"] = nil
        environment["TMPDIR"] = configuration.runtimeBase.path
        Self.applyRuntimeScope(to: &environment)
        DaemonLaunchTimings.shared.mark("daemon.status_start")
        defer { DaemonLaunchTimings.shared.mark("daemon.status_end") }
        guard let result = try? await ProcessRunner.run(
            executable: configuration.binary,
            arguments: ["--session", configuration.session, "--json", "server", "status"],
            environment: environment,
            timeout: ensureTimeout,
            clock: clock
        ), let parsed = try? Self.parseEnsure(result), parsed.status == "running" else { return nil }
        return parsed
    }

    /// Prewarms login env in `main` if uncached, and refreshes it at utility priority after launch settles.
    public static func prewarmLoginEnvironment() { Task.detached(priority: .userInitiated) { await LoginEnvironmentCache.shared.start() } } // task-owner: one-shot fill of the process-lifetime login-env cache; ends with the capture's own timeout.
    public static func refreshLoginEnvironment() { Task.detached(priority: .utility) { await LoginEnvironmentCache.shared.refresh() } } // task-owner: one-shot background refresh of the process-lifetime login-env cache; ends with the capture's own timeout.

    static func parseEnsure(_ result: ProcessResult) throws -> EnsureResult {
        // The JSON object is the last non-empty stdout line.
        let lines = String(decoding: result.stdout, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("{") }
        guard result.status == 0, let last = lines.last,
              let parsed = try? JSONCoders.decode(EnsureResult.self, from: Data(last.utf8)) else {
            // The owner is alive but still restoring after the daemon's own
            // bound: a typed error, so the window says so plainly.
            let errorLine = String(decoding: result.stderr, as: UTF8.self)
                .split(whereSeparator: \.isNewline)
                .last { $0.trimmingCharacters(in: .whitespaces).hasPrefix("{") }
            if let errorLine,
               let failure = try? JSONCoders.decode(EnsureFailure.self, from: Data(errorLine.utf8)),
               failure.code == "server.restore_timeout" {
                throw DaemonError.sessionRestoreTimedOut(failure.message ?? "")
            }
            let stderr = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let stdout = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw DaemonError.launchFailed("exit \(result.status): \(stderr.isEmpty ? stdout : stderr)")
        }
        return parsed
    }

    /// Endpoint provider for `DaemonConnection`: every (re)connect re-runs
    /// `ensure`, which restarts a crashed daemon.
    public var endpointProvider: DaemonConnection.EndpointProvider {
        let remembered = rememberedSocket
        let handoff = handoff
        let clock = clock
        return {
            // A daemon exiting for a version handoff still answers `server
            // status` for a moment: start its successor only once it is gone.
            if let exiting = handoff.exiting {
                _ = await ProcessExit.exitEvent(pid: exiting, within: .seconds(60), clock: clock)
                handoff.cancel(pid: exiting)
            }
            if let path = remembered.take() {
                if DaemonSocketMemory.acceptsConnections(path) {
                    DaemonLaunchTimings.shared.mark("daemon.remembered_socket")
                    DaemonLaunchTimings.shared.mark(DaemonLaunchTimings.reused)
                    return DaemonEndpoint(socketPath: path)
                }
            }
            return try await ensureRecordingOutcome().endpoint
        }
    }

}

/// A remembered socket path that is handed out once.
final class RememberedSocket: Sendable {
    private let path: Mutex<String?>
    init(_ path: String?) { self.path = Mutex(path) }
    func take() -> String? { path.withLock { $0.take() } }
}
