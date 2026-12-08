import CmuxNextCompat
public import Foundation

/// The home and launch knobs an app reopened by `/usr/bin/open` keeps. LaunchServices starts the app
/// with the login session's environment, not the caller's, so an app running in a throwaway home (a CI
/// drill sets `HOME` and `CFFIXED_USER_HOME`) would come back after an update or a rollback in
/// the account's real home and write that account's cmux folders. Only then does the reopen
/// pass the home on with `open --env`; a launch in the account's own home passes nothing for it.
///
/// The launch's own knobs (``launchKnobs(environment:bundled:)``) go the same way: a launch given its control socket,
/// settings file, Chief home or socket mode (a harness, a capture, a person's `open --env`) comes back with them, so
/// Restart cmux UI reopens the same instance, not the build's default one on its shared files. A launch with none
/// (the Dock, Finder, a plain `open`) passes none, so its `open` argv is what it always was.
nonisolated public struct RelaunchHome {
    public nonisolated init() {}
    /// The variables that pick the app's home.
    public static let variables = ["HOME", "CFFIXED_USER_HOME"]

    /// Launch switches without the `CMUX_NEXT_` prefix that survive the launch strip whoever set them
    /// (`LaunchIdentity` in CmuxNextControl names each): a relaunch keeps them as the launch had them.
    /// `NX_REMOTE` marks a GUI-host job's launch (no notification permission ask, DesktopNotifier): its relaunch is one too.
    public static let keptSwitches = ["CMUX_DISABLE_AUTO_UPDATE", "CMUX_DEV_KEEP_HELPERS", "CMUX_NO_CUSTOMIZATIONS",
                                      "CMUX_LIVE_CODE_DIR", "CMUX_TRACE_FILE", "CMUX_IN_TREE_PAGES", "CMUX_CAPTURE_SHELL_HOME",
                                      "CMUX_CEF_RESIZE_FENCE_MS", "NX_REMOTE"]

    /// `CMUX_NEXT_*` variables a relaunch never passes: the launch-marks pipe (a descriptor or FIFO of the caller's that
    /// means nothing to the next process) and the settings defaults every launch sets for its own build.
    public static let notKept: Set<String> = ["CMUX_NEXT_LAUNCH_MARKS_FD", "CMUX_NEXT_LAUNCH_MARKS_PATH",
                                              BuildStatePaths.settingsBuildDefaultsKey]

    /// `open` options (`--env NAME=VALUE` pairs) that keep the running app's home (``homeArguments(environment:accountHome:)``),
    /// then its launch knobs. Callers pass them as positional shell arguments (`"$@"`), never inside the script text.
    public static func openArguments(environment: [String: String] = ProcessInfo.processInfo.environment,
                                     accountHome: String? = RelaunchHome.accountHome(),
                                     bundled: [String: String] = RelaunchHome.bundledEnvironment(),
                                     own: [String: String] = RelaunchHome.buildStateFiles()) -> [String] {
        homeArguments(environment: environment, accountHome: accountHome)
            + launchKnobs(environment: environment, bundled: bundled, own: own).flatMap { ["--env", $0] }
    }

    /// The home's `open` options alone: none when `HOME` is the account's home and `CFFIXED_USER_HOME` is unset. The
    /// updater reads "launched in a custom home" from this (`UpdaterService.launchHomeOptions`); a launch knob is not one.
    public static func homeArguments(environment: [String: String] = ProcessInfo.processInfo.environment,
                                     accountHome: String? = RelaunchHome.accountHome()) -> [String] {
        let home = environment["HOME"]
        guard environment["CFFIXED_USER_HOME"] != nil || (home != nil && home != accountHome) else { return [] }
        return variables.flatMap { name in environment[name].map { ["--env", "\(name)=\($0)"] } ?? [] }
    }

    /// `NAME=VALUE` for each knob this launch was given, sorted by name: every `CMUX_NEXT_*` but ``notKept``, and the
    /// ``keptSwitches``. A value the bundle's own `LSEnvironment` gives is left to it (LaunchServices sets it again, and a
    /// relaunch into an updated bundle takes that bundle's), and so is a file the launch strip set for this build
    /// (`own`, ``BuildStatePaths/environment``): the next launch works out its own. Inherited cmux variables are gone by
    /// now (the launch strip removed them before anything ran), so what is left is what this launch was given on purpose.
    /// A secret (``isSecret(_:)``) never goes: `open`'s argv, and the helper's while it waits, are readable by any local user.
    public static func launchKnobs(environment: [String: String], bundled: [String: String],
                                   own: [String: String] = [:]) -> [String] {
        environment.keys.sorted().compactMap { key in
            guard (key.hasPrefix("CMUX_NEXT_") && !notKept.contains(key)) || keptSwitches.contains(key), !isSecret(key),
                  let value = environment[key], bundled[key] != value, own[key] != value else { return nil }
            return "\(key)=\(value)"
        }
    }

    /// A variable whose value is a secret (a socket auth token, a key, a password): a name with one of these words, unless
    /// it names where one is kept (a `_FILE`, `_DIR`, `_PATH` or keychain `_SERVICE`).
    public static func isSecret(_ name: String) -> Bool {
        let words = name.split(separator: "_")
        guard let last = words.last, !["FILE", "DIR", "PATH", "SERVICE"].contains(last) else { return false }
        return words.contains { secretWords.contains(String($0)) }
    }

    static let secretWords: Set<String> = ["TOKEN", "SECRET", "SECRETS", "PASSWORD", "PASSWORDS", "KEY", "KEYS", "AUTH",
                                           "CREDENTIAL", "CREDENTIALS", "COOKIE", "COOKIES"]

    /// The files the launch strip set for this build (``BuildStatePaths/environment``; none for NIGHTLY or stable).
    public static func buildStateFiles() -> [String: String] { BuildStatePaths.current.environment }

    /// The bundle's `LSEnvironment`, which LaunchServices copies into the process environment.
    public static func bundledEnvironment(_ bundle: Bundle = .main) -> [String: String] {
        (bundle.object(forInfoDictionaryKey: "LSEnvironment") as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
    }

    /// The account's home directory from the user database, which no environment variable changes.
    public static func accountHome() -> String? {
        guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else { return nil }
        return String(cString: directory)
    }
}
