import AppKit
import CmuxNextCompat
import Darwin
import Foundation

/// Opens this app's bundle again once this process has exited: Restart to Update for a build that
/// is already installed on disk, where Sparkle has no installer to run (``UpdaterService/installedBuild``),
/// and `cmux app relaunch`.
enum InstalledBuildRelaunch {
    /// Starts the helper and quits through the normal quit path (``NSApplication/terminate(_:)``), which keeps every session.
    /// From a run-loop callout: `relaunchKeepSessions` calls this inside a main-actor Task (a `DemandTimer` fire),
    /// and a terminate there never quit (the quit's reply needs the main queue that Task holds).
    @MainActor static func relaunch(bundle: URL) -> Bool {
        guard start(bundle: bundle) != nil else { return false }
        quit()
        return true
    }

    /// The quit of a relaunch whose helper already runs (``startForCommand(bundle:)``).
    @MainActor static func quit() {
        NSApplication.terminateFromRunLoop()
    }

    /// `cmux app relaunch`'s helper, started the moment the command is accepted, before anything in the app
    /// runs for it: if this process has not quit ``commandSignalTicks`` later, the helper sends it SIGTERM
    /// (`QuitSignal`: Quit, keep sessions), then opens the bundle once it exits. On 2026-12-04 an accepted
    /// relaunch of Leo's NIGHTLY (load ~250, swap full) never reached its quit: the app stayed up for a
    /// minute until a second, manual Quit and Keep Sessions, and the helper, started only from the delayed
    /// quit, never ran (ask-eb1048cc7e). Returns the helper's stop (a refused quit ends it, so it neither
    /// signals nor opens), or nil when it could not start.
    @MainActor static func startForCommand(bundle: URL) -> (@MainActor @Sendable () -> Void)? {
        guard let helper = start(bundle: bundle, signalAfterTicks: commandSignalTicks) else { return nil }
        let pid = helper.processIdentifier
        // The helper is this process's child and is reaped only once it exits, so its pid is still its own here.
        return { _ = Darwin.kill(pid, SIGTERM) }
    }

    /// Waits for `$1` (this app's pid) to exit, at most `$2` ticks (a refused quit never leaves
    /// the helper behind), then opens the bundle `$0`. With `$3` above zero, at that tick a pid still
    /// running gets one SIGTERM (Quit, keep sessions; never a kill). Any further arguments are `open`
    /// options: the running app's home (``RelaunchHome``), so an app in a custom home reopens in it.
    static let script = #"""
    n=0
    while /bin/kill -0 "$1" 2>/dev/null && [ "$n" -lt "$2" ]; do
      if [ "$3" -gt 0 ] && [ "$n" -eq "$3" ]; then /bin/kill -TERM "$1" 2>/dev/null; fi
      /bin/sleep 0.2; n=$((n+1))
    done
    /bin/kill -0 "$1" 2>/dev/null && exit 0
    shift 3
    exec /usr/bin/open "$@" "$0"
    """#

    /// How long the helper waits for the quit: 5 ticks a second, two minutes.
    static let maxTicks = 600

    /// How long `cmux app relaunch` waits for its own quit before the helper asks with SIGTERM: 15 s.
    /// The quit's own steps are bounded well inside it (a 300 ms answer lead, a 700 ms save before the
    /// windows leave, a 10 s reply watchdog, a 4 s keep deadline once decided), so a SIGTERM only reaches
    /// an app whose quit never started.
    static let commandSignalTicks = 75

    static func arguments(bundle: URL, pid: pid_t, signalAfterTicks: Int = 0,
                          openOptions: [String] = RelaunchHome.openArguments()) -> [String] {
        ["/bin/sh", "-c", script, bundle.path, String(pid), String(maxTicks), String(signalAfterTicks)] + openOptions
    }

    /// Starts the helper; nil when it could not start (the app then stays).
    static func start(bundle: URL, signalAfterTicks: Int = 0) -> Process? {
        // main-actor-ok: one spawn of /bin/sh on the person's Restart click or a relaunch command; the app quits next, so nothing is left to stall.
        let process = Process()
        let args = arguments(bundle: bundle, pid: getpid(), signalAfterTicks: signalAfterTicks)
        process.executableURL = URL(fileURLWithPath: args[0])
        process.arguments = Array(args.dropFirst())
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return (try? process.run()) != nil ? process : nil
    }
}
