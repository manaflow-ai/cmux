import CmuxNextCompat
import CmuxNextControl
import CmuxNextProcessEnvironment
import CmuxNextSettings
import CmuxNextTerminal
import CmuxNextUpdater
import Foundation

/// This process's environment writes, in launch order, then the freeze.
/// `CmuxNextApp.main` calls it before any thread starts and before
/// `ghostty_init`: libghostty keeps a copy of `environ` from `ghostty_init`,
/// so a later setenv or unsetenv crashes it (cx-9dh7). Each write site goes
/// through `ProcessEnvironmentGuard.write`, so a write moved after the freeze
/// stops a debug build (check: crash_ratchet.py env_write,
/// env-write-allowlist.json).
extension CmuxNextApp {
    /// - Returns: The app's log line naming the inherited variables it dropped (the names only, never values: a launch knob lost to another cmux's terminal shows there), nil for none; the caller writes it after the freeze.
    @discardableResult static func prepareLaunchEnvironment(environmentGuard: ProcessEnvironmentGuard = .process) -> String? {
        // Cmux variables inherited from a shell inside another cmux, so they
        // cannot pick this app's socket, tag, or daemon session; then this build's own
        // space and, for a DEV build, its own settings and state files (BuildStatePaths).
        let stripped = LaunchIdentity.stripInheritedEnvironment(settingsBuildDefaults: .thisBuild, environmentGuard: environmentGuard)
#if DEBUG
        applyConfigFileArgument(environmentGuard: environmentGuard)
#endif
        GhosttyRuntime.prepareProcessEnvironment(environmentGuard: environmentGuard)
        LaunchMarkSink.dropInheritedDescriptor(environmentGuard: environmentGuard)
        environmentGuard.freeze()
        return stripped.isEmpty ? nil : "cmux: ignored inherited \(stripped.joined(separator: " "))"
    }

#if DEBUG
    /// DEBUG: `--config-file PATH` launches on another cmux-next.json, as
    /// `CMUX_NEXT_CONFIG_FILE` does. A capture slot's launcher passes app
    /// arguments but not environment, so this gives a slot its own settings
    /// instead of the mini's shared file. Set before the freeze, so the
    /// daemon and agents started from here read the same file.
    static func applyConfigFileArgument(_ arguments: [String] = ProcessInfo.processInfo.arguments,
                                        environmentGuard: ProcessEnvironmentGuard) {
        guard let flag = arguments.firstIndex(of: "--config-file"), arguments.indices.contains(flag + 1) else { return }
        let path = arguments[flag + 1]
        guard !path.isEmpty, !path.hasPrefix("--") else { return }
        environmentGuard.write("CmuxNextApp.applyConfigFileArgument") {
            setenv(CmuxConfigFile.overrideKey, path, 1)
        }
    }
#endif
}
