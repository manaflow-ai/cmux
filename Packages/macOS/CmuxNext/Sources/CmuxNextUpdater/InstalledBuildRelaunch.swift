import AppKit
import CmuxNextCompat
import CmuxNextWakeups
import Darwin
import Foundation

/// Opens this app's bundle again once this process has exited: Restart to Update for a build that
/// is already installed on disk, where Sparkle has no installer to run (``UpdaterService/installedBuild``).
/// Started only by the person's click.
enum InstalledBuildRelaunch {
    /// Holds the per-owner in-flight guard so rapid double-clicks do not spawn duplicate relaunch helpers.
    @MainActor final class Launcher {
        private var inFlight = false

        /// Starts the helper off the main thread and quits through the normal quit path (``NSApplication/terminate(_:)``), which keeps every session.
        /// From a run-loop callout: `relaunchKeepSessions` calls this inside a main-actor Task (a `DemandTimer` fire),
        /// and a terminate there never quit (the quit's reply needs the main queue that Task holds).
        func relaunch(bundle: URL) -> Bool {
            guard !inFlight else { return false }
            inFlight = true
            // task-owner: InstalledBuildRelaunch.relaunch: spawns the relaunch helper off main once, then terminates the app.
            Task {
                guard await InstalledBuildRelaunch.start(bundle: bundle) else {
                    self.inFlight = false
                    return
                }
                NSApplication.terminateFromRunLoop()
            }
            return true
        }
    }

    /// Returns a `@MainActor` relaunch action with its own in-flight guard (no global mutable static).
    @MainActor static func makeAction(bundle: URL) -> () -> Void {
        let launcher = Launcher()
        return { _ = launcher.relaunch(bundle: bundle) }
    }

    /// Waits for `$1` (this app's pid) to exit, at most `$2` ticks (a refused quit never leaves
    /// the helper behind), then opens the bundle `$0`. Any further arguments are `open` options:
    /// the running app's home (``RelaunchHome``), so an app in a custom home reopens in it.
    nonisolated static let script = #"""
    n=0
    while /bin/kill -0 "$1" 2>/dev/null && [ "$n" -lt "$2" ]; do /bin/sleep 0.2; n=$((n+1)); done
    /bin/kill -0 "$1" 2>/dev/null && exit 0
    shift 2
    exec /usr/bin/open "$@" "$0"
    """#

    /// How long the helper waits for the quit: 5 ticks a second, two minutes.
    nonisolated static let maxTicks = 600

    nonisolated static func arguments(bundle: URL, pid: pid_t, openOptions: [String] = RelaunchHome.openArguments()) -> [String] {
        ["/bin/sh", "-c", script, bundle.path, String(pid), String(maxTicks)] + openOptions
    }

    /// Starts the helper off the main thread; false when it could not start (the app then stays).
    @concurrent nonisolated static func start(bundle: URL) async -> Bool {
        let process = Process()
        let args = arguments(bundle: bundle, pid: getpid())
        process.executableURL = URL(fileURLWithPath: args[0])
        process.arguments = Array(args.dropFirst())
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let launcher = ProcessLauncher(label: "com.cmuxterm.next.relaunch", priority: .userBlocking)
        return (try? await launcher.launched(process)) != nil
    }
}
