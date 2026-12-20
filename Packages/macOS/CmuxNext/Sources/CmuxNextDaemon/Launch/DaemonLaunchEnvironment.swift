import CmuxNextCompat
import Foundation

/// Compute launch inputs before spawning an owner. Keep disk checks
/// and login-shell state behind the environment provider.
enum DaemonLaunchEnvironment {
    static func app(
        build: BuildIdentity, bundle: Bundle, stateDirectory: URL?,
        processEnvironment: [String: String], terminalEnvironment: [String: String],
        daemonEnvironment: [String: String]
    ) -> @Sendable () async -> [String: String] {
        var overrides = terminalEnvironment
        if let stateDirectory { overrides["CMUX_TUI_STATE_DIR"] = stateDirectory.path }
        // A terminal the daemon starts with no caller env gets this env; its
        // shell integration keeps the bundled `cmux` first (cmux-tui `cli_path`).
        let cli = bundle.resourceURL.map { BundledCLIEnvironment(binDirectory: $0.path + "/bin", pathIntegration: nil) }
        let environment = appEnvironment(cache: .shared, base: processEnvironment, overrides: overrides, cli: cli)
        // A DEV build runs the owner under "cmux Files (dev)" (docs/cmux-files-host.md), so its terminals' Files and Folders
        // checks are one identity's for every DEV build. The helper check reads the disk, so it runs with the ensure, not here.
        let bundleURL = bundle.bundleURL, bundleIdentifier = bundle.bundleIdentifier
        return {
            let ownerEnvironment = filesHostEnvironment(bundleURL: bundleURL, bundleIdentifier: bundleIdentifier,
                                                        processEnvironment: processEnvironment)
                .merging(daemonEnvironment) { _, given in given }
                .merging(DaemonAcpmuxHome.environment(build: build, processEnvironment: processEnvironment)) { given, _ in given }
            return await environment().merging(ownerEnvironment) { _, owner in owner }
        }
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
    static func chief(_ base: [String: String]) -> [String: String] {
        let kept = ["HOME", "USER", "LOGNAME", "PATH", "LANG", "LC_ALL", "SHELL", "CMUX_TUI_CHIEF_TOOLS_SOCKET",
                    "CMUX_TUI_CHIEF_BRAINS", DaemonLauncher.buildSpaceKey, DaemonLauncher.egressModeKey]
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

    /// The app launcher's `server ensure` environment: the login
    /// environment `cache` has now (`LoginEnvironmentCache.immediate()`:
    /// this launch's capture, else the one remembered from the last launch,
    /// else the app's own), filtered, plus the app's identity keys and
    /// `overrides`, then `cli` (the bundled `cmux` first on `PATH`). It
    /// never waits for `$SHELL -l -i`, which takes 5-17 s on some setups;
    /// the app's terminals do not depend on it, because each carries its
    /// own login `env` (`TerminalEnvironment.shared`).
    private static func appEnvironment(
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

}
