public import Foundation
import os
public import CmuxNextCompat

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
        /// Base of the owner's socket directory, sent as `TMPDIR` (cmux-tui
        /// puts sockets under `$XDG_RUNTIME_DIR` or `$TMPDIR`). The owner's
        /// identity is the state directory, so the socket must not move with
        /// whatever `TMPDIR` the app happened to be launched with: an app
        /// launched with another `TMPDIR` would miss the live owner, spawn a
        /// second one that cannot take the session lock, and never connect.
        /// Defaults to the user's Darwin temp directory, which is fixed per user.
        public var runtimeBase: URL
        /// `server ensure --terminal-reap-grace-seconds`: how long the owner
        /// keeps a terminal with no tab before it ends it (`keep` exempts
        /// one). cmux-tui reaps only when started with the option; the app
        /// keeps a closed tab's terminal 30 s for Reopen Closed Tab and a
        /// closed workspace, then ends it so closed tabs never leak PTYs.
        /// An owner that is already running keeps the grace it started with.
        public var terminalReapGraceSeconds: UInt32
        /// The socket the last connection used (`DaemonSocketMemory`). The
        /// first endpoint request returns it when it accepts a connection,
        /// skipping the `server status` spawn; later ones (reconnects) run
        /// `ensure`, which restarts a crashed daemon.
        public var rememberedSocket: String?
        /// The app's install key (P8 3b-2): handed on stdin to an owner that
        /// `ensure` spawns, and proved by `client-hello` on each connection.
        public var installKey: FrontendInstallKey?
        /// True when `binary` is the app bundle's own `bin/cmux-tui`, built from this tree. That build always accepts
        /// `--terminal-reap-grace-seconds` (since c40e1186701d), so the launcher passes it without the `--help` probe,
        /// which can time out on a loaded machine and start an owner that never reaps. An external binary
        /// (`CMUX_NEXT_TUI_BIN`) is still probed, and never gets `webSocketPageOrigins` (``pageListenerArguments(_:)``).
        public var binaryIsBundled: Bool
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
        /// `"running"` or `"started"`.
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
    /// `configuration.rememberedSocket` until the first endpoint request of
    /// any provider of this launcher takes it: the startup loop's retries
    /// and every reconnect then ask the owner (`ensure`), so a hung daemon
    /// behind a live socket cannot keep a retry loop away from `ensure`.
    private let rememberedSocket: RememberedSocket
    /// Version handoff state (`handOffIfStale`).
    let handoff = DaemonHandoffState()
    /// How the last endpoint `ensure` ended: the gate of Restart cmux-tui (DaemonLauncher+Replace).
    public let ensureOutcome = EnsureOutcome()
    let clock: any Clock<Duration>
    private let ensureTimeout: Duration
    /// Hard cap on one `server ensure` from a binary that reports no restore
    /// progress. A bundled binary has none: the daemon ends its wait once the
    /// owner made no progress for 2 minutes (`server.restore_timeout`), and an
    /// owner that restores a large registry for longer is awaited, never cut off.
    static let ensureRestoreCap: Duration = .seconds(150)
    private let environmentProvider: @Sendable () async -> [String: String]

    public init(
        configuration: Configuration,
        environment: @escaping @Sendable () async -> [String: String],
        ensureTimeout: Duration = .seconds(20),
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.configuration = configuration
        rememberedSocket = RememberedSocket(configuration.rememberedSocket)
        self.environmentProvider = environment
        self.ensureTimeout = ensureTimeout
        self.clock = clock
    }

    /// The standard app launcher: bundled binary, session and state of the app's own
    /// build (``appNames(build:applicationSupport:)``; never an inherited `CMUX_TAG`), login-shell environment captured
    /// once per launch and remembered for the next (`LoginEnvironmentCache`). `terminalEnvironment` (the app's `CMUX_SOCKET_PATH`,
    /// `CMUX_BUNDLE_ID`, `CMUX_TAG`) and the bundled `cmux` (`<Resources>/bin` first) reach every shell it spawns;
    /// `daemonEnvironment` joins only `server ensure`; every cmux-tui process takes `CMUX_APPS_FIRST_PARTY_DIR` out of its
    /// environment at startup and honors it only inside its own app bundle, so no child inherits it (bead cx-e0cs).
    public static func forApp(
        build: BuildIdentity,
        terminalEnvironment: [String: String],
        daemonEnvironment: [String: String] = [:], webSocketPageOrigins: [String] = [],
        bundle: Bundle = .main,
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        socketMemory: DaemonSocketMemory = DaemonSocketMemory(),
        applicationSupport: URL = DaemonLauncher.applicationSupportDirectory(),
        health: DaemonHealthSink? = nil
    ) throws -> DaemonLauncher {
        let binary = try resolveBinary(bundle: bundle, environment: processEnvironment)
        DaemonLaunchTimings.shared.mark("daemon.binary_resolved")
        let (session, stateDirectory) = appNames(build: build, applicationSupport: applicationSupport, log: true)
        let keyStore = FrontendInstallKeyStores.forApp(stateDirectory: stateDirectory, session: session, nextSupport: nextSupport(applicationSupport))
        let configuration = Configuration(binary: binary, session: session, stateDirectory: stateDirectory,
                                          rememberedSocket: socketMemory.socket(session: session).flatMap {
                                              DaemonLaunchRules.rememberedSocketFits($0, home: processEnvironment["HOME"]) ? $0 : nil
                                          },
                                          installKey: keyStore?.loadOrCreate(),
                                          binaryIsBundled: isBundledBinary(binary, bundle: bundle), webSocketPageOrigins: webSocketPageOrigins)
        var overrides = terminalEnvironment
        if let stateDirectory { overrides["CMUX_TUI_STATE_DIR"] = stateDirectory.path }
        // A terminal the daemon starts with no caller env gets this env; its
        // shell integration keeps the bundled `cmux` first (cmux-tui `cli_path`).
        let cli = bundle.resourceURL.map { BundledCLIEnvironment(binDirectory: $0.path + "/bin", pathIntegration: nil) }
        let environment = appEnvironment(cache: .shared, base: processEnvironment, overrides: overrides, cli: cli)
        // A DEV build runs the owner under "cmux Files (dev)" (docs/cmux-files-host.md), so its
        // terminals' Files and Folders checks are one identity's for every DEV build.
        // The helper check reads the disk, so it runs with the ensure, not here.
        let bundleURL = bundle.bundleURL, bundleIdentifier = bundle.bundleIdentifier
        let acpmuxHome = acpmuxHomeEnvironment(build: build, processEnvironment: processEnvironment,
                                               accountHome: FileManager.default.homeDirectoryForCurrentUser)
        var launcher = DaemonLauncher(configuration: configuration, environment: {
            let ownerEnvironment = filesHostEnvironment(bundleURL: bundleURL, bundleIdentifier: bundleIdentifier,
                                                        processEnvironment: processEnvironment)
                .merging(daemonEnvironment) { _, given in given }
                .merging(acpmuxHome) { given, _ in given }
            return await environment().merging(ownerEnvironment) { _, owner in owner }
        })
        launcher.health = health
        return launcher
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
    /// environment and runs only when `server ensure` spawns an owner, never here: the Chief's
    /// (`ChiefConversationOwner.ownerEnvironment`) checks the acpmux executable's signature, a
    /// read of the whole file that held the main thread 2.86 s at launch.
    public static func forChief(
        session: String,
        stateDirectory: URL,
        bundle: Bundle = .main,
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment,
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
        let filesHost: @Sendable () -> [String: String] = {
            filesHostEnvironment(bundleURL: bundleURL, bundleIdentifier: bundleIdentifier,
                                 processEnvironment: processEnvironment)
        }
        if let ownerEnvironment {
            return DaemonLauncher(configuration: configuration, environment: {
                chiefEnvironment(await ownerEnvironment()).merging(filesHost()) { _, host in host }
            })
        }
        let environment = chiefEnvironment(processEnvironment)
        return DaemonLauncher(configuration: configuration, environment: { environment.merging(filesHost()) { _, host in host } })
    }

    /// `ACPMUX_HOME` for the app's daemon when the app runs on a `HOME` other than the account's (a fleet step's
    /// own HOME, a fresh-HOME launch check): the app keeps its acpmux under the account's home
    /// (`AcpmuxEnvironment.resolve`, `homeDirectoryForCurrentUser`), while cmux-tui derives the home from `HOME`
    /// (acp.rs `daemon_acpmux_home`). Without it the daemon's agent message pump asked a socket nobody serves and
    /// every `cmux chat send --wait` stayed queued with no attempt (cloud move matrix run 48517462712). Nothing
    /// when the two homes agree (the usual app: the daemon derives the same home) or a Debug test root is set.
    static func acpmuxHomeEnvironment(build: BuildIdentity, processEnvironment: [String: String],
                                      accountHome: URL) -> [String: String] {
        guard processEnvironment["CMUX_NEXT_ACPMUX_ROOT"]?.isEmpty ?? true,
              let home = processEnvironment["HOME"], !home.isEmpty else { return [:] }
        let canonical = { (url: URL) in url.standardizedFileURL.resolvingSymlinksInPath().path }
        guard canonical(URL(fileURLWithPath: home, isDirectory: true)) != canonical(accountHome) else { return [:] }
        return ["ACPMUX_HOME": build.acpmuxHome(userHome: accountHome).path]
    }

    /// `CMUX_TUI_OWNER_LAUNCHER` for `server ensure` when the app at `bundleURL` is a DEV build that embeds
    /// "cmux Files (dev)" (``FilesHost``), else nothing.
    static func filesHostEnvironment(bundleURL: URL, bundleIdentifier: String?,
                                     processEnvironment: [String: String]) -> [String: String] {
        FilesHost(bundleURL: bundleURL, bundleIdentifier: bundleIdentifier,
                  environment: processEnvironment)?.ownerEnvironment ?? [:]
    }

    /// The Chief owner's `server ensure` environment: the user's basic
    /// variables only, never a build's `CMUX_*` identity; the brain's tools socket (chief.*) and
    /// what the owner needs to run the other Chiefs' brains (`CMUX_TUI_CHIEF_BRAINS`); and the
    /// app's settings file when it runs on its own (`CMUX_NEXT_CONFIG_FILE`, which `LaunchIdentity`
    /// strips when inherited from another cmux), so the owner and its brains read the file the app
    /// writes, as the app's own daemon does. Also the
    /// R-DAEMON-STATE input lane switch from the app's launch knobs (``DaemonDiagnosticKnobs``):
    /// the Chief owner follows the same rules as the app's own daemon, so its off switch must reach it too.
    ///
    /// `CMUX_BUILD_SPACE` is kept: it is this build's cloud data space (cmux-tui `cmux-build-space`), not an
    /// identity that would make the owner another build's, and without it a dev build's Chief (its conversations,
    /// automations and hands) would reach nightly's cloud data. A dev build's own Chief home
    /// (``ChiefHome``) makes the owner this build's alone, so no other build or space shares it.
    public static func chiefEnvironment(_ base: [String: String]) -> [String: String] {
        let kept = ["HOME", "USER", "LOGNAME", "PATH", "LANG", "LC_ALL", "SHELL", "CMUX_TUI_CHIEF_TOOLS_SOCKET",
                    "CMUX_TUI_CHIEF_BRAINS", buildSpaceKey, egressModeKey]
        var environment = base.filter { kept.contains($0.key) }
        // The same absolute path the app's terminals and daemon get (``SettingsFileOverride``).
        let home = base["HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        if let file = SettingsFileOverride(environment: base, home: home).path {
            environment[SettingsFileOverride.key] = file
        }
        let knobs = DaemonDiagnosticKnobs(processEnvironment: base).daemonEnvironment
        for name in DaemonDiagnosticKnobs.chiefOwnerDaemonNames {
            if let value = knobs[name] {
                environment[name] = value
            }
        }
        return environment
    }

    /// The variable that carries a build's cloud data space to its Rust children (cmux-tui `cmux-build-space`).
    public static let buildSpaceKey = "CMUX_BUILD_SPACE"
    /// The build's egress mode (`LaunchIdentity.egressModeKey`), kept for every Rust child so it enforces as the app does.
    public static let egressModeKey = "CMUX_EGRESS"

    /// The app launcher's `server ensure` environment: the login
    /// environment `cache` has now (`LoginEnvironmentCache.immediate()`:
    /// this launch's capture, else the one remembered from the last launch,
    /// else the app's own), filtered, plus the app's identity keys and
    /// `overrides`, then `cli` (the bundled `cmux` first on `PATH`). It
    /// never waits for `$SHELL -l -i`, which takes 5-17 s on some setups;
    /// the app's terminals do not depend on it, because each carries its
    /// own login `env` (`TerminalEnvironment.shared`).
    static func appEnvironment(
        cache: LoginEnvironmentCache,
        base: [String: String],
        overrides: [String: String],
        cli: BundledCLIEnvironment? = nil
    ) -> @Sendable () async -> [String: String] {
        {
            DaemonLaunchTimings.shared.mark("daemon.login_env_start")
            let login = await cache.immediate()
            DaemonLaunchTimings.shared.mark("daemon.login_env_end")
            let environment = LoginEnvironment.shared.daemonEnvironment(login: login, base: base, overrides: overrides)
            return cli?.apply(to: environment) ?? environment
        }
    }

    // MARK: - Resolution

    /// `CMUX_NEXT_TUI_BIN`, then `Contents/Resources/bin/cmux-tui`.
    public static func resolveBinary(bundle: Bundle, environment: [String: String]) throws -> URL {
        var searched: [String] = []
        let fileManager = FileManager.default
        if let override = environment[binaryOverrideKey], !override.isEmpty {
            searched.append(override)
            if fileManager.isExecutableFile(atPath: override) { return URL(fileURLWithPath: override) }
        }
        if let resources = bundle.resourceURL {
            let bundled = resources.appendingPathComponent("bin/cmux-tui")
            searched.append(bundled.path)
            // A copy Sparkle unpacked to install from is deleted after the install: a daemon started
            // from it keeps running a stale binary no `cmux app try` can name. The installed app,
            // relaunched by the updater, starts the daemon from its own bin.
            if isUpdaterStagingPath(bundled.path) { throw DaemonError.binaryNotFound(searched: searched) }
            if fileManager.isExecutableFile(atPath: bundled.path) { return bundled }
        }
        throw DaemonError.binaryNotFound(searched: searched)
    }

    /// True when `path` is inside Sparkle's installer staging folder (`org.sparkle-project.Sparkle`).
    public static func isUpdaterStagingPath(_ path: String) -> Bool {
        URL(fileURLWithPath: path).pathComponents.contains("org.sparkle-project.Sparkle")
    }

    /// True when `binary` is `bundle`'s `Contents/Resources/bin/cmux-tui`.
    static func isBundledBinary(_ binary: URL, bundle: Bundle) -> Bool {
        guard let resources = bundle.resourceURL else { return false }
        let bundled = resources.appendingPathComponent("bin/cmux-tui")
        return binary.standardizedFileURL.resolvingSymlinksInPath().path
            == bundled.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// The untagged channel builds (bundle id to channel), each with its own
    /// daemon session and state. Mirrors `ControlSocketPath.channelBundleIDs`
    /// and cmux-tui's `app_identity.rs` `CHANNELS`. Release
    /// (`com.cmuxterm.app`) is not here: it keeps `cmux-app`.
    public static let channelBundleIDs = [
        ("com.cmuxterm.app.nightly", "nightly"),
        ("com.cmuxterm.app.rc", "rc"),
        ("com.cmuxterm.app.staging", "staging"),
    ]

    /// `cmux-app`, or `cmux-app-<tag>` with the tag reduced to a safe single
    /// path component (a kept name, ``BuildIdentity/appSession``).
    public static func sessionName(tag: String?) throws -> String {
        guard let tag else { return "cmux-app" }
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        let cleaned = String(tag.map { allowed.contains($0) ? $0 : "-" })
            .trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        guard !cleaned.isEmpty else { throw DaemonError.invalidSessionName(tag) }
        return "cmux-app-\(cleaned)"
    }

    /// `~/Library/Application Support/cmux-next/tags/<tag>/tui`.
    public static func tagStateDirectory(tag: String) -> URL {
        tagStateDirectory(tag: tag, applicationSupport: applicationSupportDirectory())
    }

    /// `<applicationSupport>/cmux-next/tags/<tag>/tui`.
    public static func tagStateDirectory(tag: String, applicationSupport: URL) -> URL {
        let component = (try? sessionName(tag: tag).dropFirst("cmux-app-".count)).map(String.init) ?? "default"
        return nextSupport(applicationSupport).appendingPathComponent("tags/\(component)/tui", isDirectory: true)
    }

    /// NEXT's own folder in `applicationSupport`, `cmux-next`, which holds the
    /// daemon state of every build (``BuildIdentity/daemonStateDirectory(appSupport:)``).
    /// Classic cmux owns `cmux` beside it: NEXT keeps nothing there, so removing
    /// classic never removes NEXT's workspaces (``StateFolderMove`` moved what
    /// older builds kept there).
    public static func nextSupport(_ applicationSupport: URL = applicationSupportDirectory()) -> URL {
        NextSupport(applicationSupport: applicationSupport).folder
    }

    /// The user's `~/Library/Application Support`.
    public static func applicationSupportDirectory() -> URL {
        NextSupport.applicationSupportDirectory()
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
    public func ensure() async throws -> EnsureResult {
        try await ensure(takingOverFrom: nil)
    }

    /// `ensure`, or with `takingOverFrom` a new owner that takes the session over warm from that
    /// running owner (`--take-over-from`, RFD 0082 path 4): never the running owner as the answer.
    func ensure(takingOverFrom takeOver: DaemonIdentity?) async throws -> EnsureResult {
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
            DaemonLaunchTimings.shared.mark(ensured.status == "started" ? DaemonLaunchTimings.spawned : DaemonLaunchTimings.reused)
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
    func runningOwner() async -> EnsureResult? {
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

    /// Starts capturing the login environment now, so the first terminals
    /// have it as early as possible and the next launch remembers it. Call
    /// at the top of `main`; the capture runs off the main thread.
    public static func prewarmLoginEnvironment() {
        // task-owner: one-shot fill of the process-lifetime login-env cache; ends with the capture's own timeout.
        Task.detached(priority: .userInitiated) { await LoginEnvironmentCache.shared.start() }
    }

    static func parseEnsure(_ result: ProcessResult) throws -> EnsureResult {
        // The JSON object is the last non-empty stdout line.
        let lines = String(decoding: result.stdout, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("{") }
        guard result.status == 0, let last = lines.last,
              let parsed = try? JSONDecoder().decode(EnsureResult.self, from: Data(last.utf8)) else {
            // The owner is alive but still restoring after the daemon's own
            // bound: a typed error, so the window says so plainly.
            let errorLine = String(decoding: result.stderr, as: UTF8.self)
                .split(whereSeparator: \.isNewline)
                .last { $0.trimmingCharacters(in: .whitespaces).hasPrefix("{") }
            if let errorLine,
               let failure = try? JSONDecoder().decode(EnsureFailure.self, from: Data(errorLine.utf8)),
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

    /// Asks the running owner to exit (version handoff), then ensures a new
    /// one from this binary. PTY hosts survive and are adopted. An owner with
    /// `daemon-takeover-v1` is taken over warm instead, with no stop.
    public func restartDaemon(identity: DaemonIdentity, using connection: DaemonConnection) async throws -> EnsureResult {
        if configuration.binaryIsBundled, identity.supports(Self.takeOverCapability) {
            return try await ensure(takingOverFrom: identity)
        }
        _ = try await connection.request(ShutdownDaemonRequest(pid: identity.pid, generation: identity.generation))
        return try await ensure()
    }
}

/// A remembered socket path that is handed out once.
final class RememberedSocket: Sendable {
    private let path: Mutex<String?>
    init(_ path: String?) { self.path = Mutex(path) }
    func take() -> String? { path.withLock { $0.take() } }
}
