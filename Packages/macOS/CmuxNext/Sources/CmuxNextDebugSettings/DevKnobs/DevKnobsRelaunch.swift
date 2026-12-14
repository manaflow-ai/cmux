#if DEBUG
import CmuxNextCompat
import CmuxNextUpdater
import Foundation

/// A DEV build's relaunch onto a data profile (Dev Knobs > Data Profile, "Reset to Fresh Install"): the
/// app quits through its normal quit, and a helper opens the same bundle again once it has exited, with
/// `CMUX_NEXT_STATE_ROOT` naming the profile's folder (``NextSupport/stateRootKey``: its Application
/// Support, Caches and sign-ins are the folder's, so a new folder is a fresh install), or empty for the
/// build's own data. Nothing is deleted: the default profile's data stays where it is, and switching back
/// relaunches on it.
///
/// LaunchServices starts the app with the login session's environment, so the reopen passes the few
/// launch variables a DEV build keeps (``keptVariables``) and its home (``RelaunchHome``) with `open --env`.
nonisolated enum DevKnobsRelaunch {
    /// Makes the profile folder `$3` (when not empty), waits for `$1` (this app's pid) to exit, at most `$2`
    /// ticks of 0.2 s (a refused quit leaves no helper behind), then opens the bundle `$0` with the rest as
    /// `open` options.
    static let script = #"""
    [ -n "$3" ] && /bin/mkdir -p "$3"
    n=0
    while /bin/kill -0 "$1" 2>/dev/null && [ "$n" -lt "$2" ]; do /bin/sleep 0.2; n=$((n+1)); done
    /bin/kill -0 "$1" 2>/dev/null && exit 0
    shift 3
    exec /usr/bin/open "$@" "$0"
    """#

    /// Two minutes of 0.2 s ticks.
    static let maxTicks = 600

    /// The launch variables the reopen keeps: where this build's Debug Settings and dev knobs live, the
    /// control socket a harness named, and the egress and flag overrides. Not the settings and state paths
    /// `prepareLaunchEnvironment` derives (``BuildStatePaths/childEnvironmentKeys``): the profile's state root
    /// derives them anew.
    static let keptVariables = ["CMUX_NEXT_DEBUG_TUNABLES_FILE", "CMUX_NEXT_SOCKET_PATH", "CMUX_EGRESS", "CMUX_FEATURE_FLAGS"]

    /// `open` options: the home, ``keptVariables``, and the state root (empty: none).
    static func openArguments(stateRoot: String?, environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        var out = RelaunchHome.openArguments(environment: environment)
        for name in keptVariables {
            if let value = environment[name], !value.isEmpty { out += ["--env", "\(name)=\(value)"] }
        }
        out += ["--env", "\(NextSupport.stateRootKey)=\(stateRoot ?? "")"]
        return out
    }

    static func arguments(bundle: URL, pid: pid_t, stateRoot: String?) -> [String] {
        ["/bin/sh", "-c", script, bundle.path, String(pid), String(maxTicks), stateRoot ?? ""] + openArguments(stateRoot: stateRoot)
    }

    /// Starts the helper; the caller then quits. Throws when the helper could not start (the app then stays). Off
    /// the main thread (the dev knobs' file queue, after the save it follows).
    static func startHelper(bundle: URL, pid: pid_t, stateRoot: String?) throws {
        let args = arguments(bundle: bundle, pid: pid, stateRoot: stateRoot)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: args[0])
        process.arguments = Array(args.dropFirst())
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }
}
#endif
