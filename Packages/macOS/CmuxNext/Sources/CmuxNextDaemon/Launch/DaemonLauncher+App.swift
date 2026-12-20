public import CmuxNextCompat
public import Foundation

extension DaemonLauncher {
    /// The build selects the session, never an inherited CMUX_TAG. Spawned shells
    /// get the bundled CLI and terminal environment. Only ensure gets daemonEnvironment.
    public static func forApp(
        build: BuildIdentity,
        terminalEnvironment: [String: String],
        daemonEnvironment: [String: String] = [:], webSocketPageOrigins: [String] = [],
        bundle: Bundle = .main,
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        socketMemory: DaemonSocketMemory = DaemonSocketMemory(),
        applicationSupport: URL = DaemonLauncher.applicationSupportDirectory(),
        health: DaemonHealthSink? = nil, secondCopy: Bool = false
    ) throws -> DaemonLauncher {
        let binary = try resolveBinary(bundle: bundle, environment: processEnvironment)
        DaemonLaunchTimings.shared.mark("daemon.binary_resolved")
        let (session, stateDirectory) = appNames(build: build, applicationSupport: applicationSupport, log: true)
        let keyStore = FrontendInstallKeyStores.forApp(stateDirectory: stateDirectory, session: session, nextSupport: nextSupport(applicationSupport))
        var configuration = Configuration(binary: binary, session: session, stateDirectory: stateDirectory,
                                          rememberedSocket: socketMemory.socket(session: session).flatMap {
                                              DaemonLaunchRules.rememberedSocketFits($0, home: processEnvironment["HOME"]) ? $0 : nil
                                          },
                                          installKey: keyStore?.loadOrCreate(),
                                          binaryIsBundled: isBundledBinary(binary, bundle: bundle), webSocketPageOrigins: webSocketPageOrigins)
        configuration.attachOnly = secondCopy
        let environment = DaemonLaunchEnvironment.app(
            build: build, bundle: bundle, stateDirectory: stateDirectory,
            processEnvironment: processEnvironment, terminalEnvironment: terminalEnvironment,
            daemonEnvironment: daemonEnvironment
        )
        var launcher = DaemonLauncher(configuration: configuration, environment: environment)
        launcher.health = health
        return launcher
    }

    /// The variable that carries a build's cloud data space to its Rust children (cmux-tui `cmux-build-space`).
    public static let buildSpaceKey = "CMUX_BUILD_SPACE"
    /// The build's egress mode (`LaunchIdentity.egressModeKey`), kept for every Rust child so it enforces as the app does.
    public static let egressModeKey = "CMUX_EGRESS"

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

}
