import CmuxNextCompat
import Darwin
import Foundation

/// Opens this app's bundle again once this process has exited: Restart to Update for a build that
/// is already installed on disk, where Sparkle has no installer to run (``UpdaterService/installedBuild``),
/// and Restart cmux UI (`relaunchKeepSessions`, `cmux app relaunch`), which reopens the same bundle.
/// Started only by the person's click or an explicit command.
///
/// The helper is the rollback's (``RollbackSwap/relaunchCommand(pid:app:waiter:opener:openOptions:)``): it waits on
/// the kernel's exit event for this pid (`caffeinate -w`, no polling), then `open -n`s the bundle with the launch's
/// home and knobs (``RelaunchHome``). The old helper polled `kill -0` every 200 ms and opened with a plain `open`,
/// which LaunchServices can resolve to the dying instance (nothing then starts).
enum InstalledBuildRelaunch {
    static func arguments(bundle: URL, pid: pid_t, openOptions: [String] = RelaunchHome.openArguments()) -> [String] {
        RollbackSwap.relaunchCommand(pid: pid, app: bundle, openOptions: openOptions)
    }

    /// The updater's starter (`UpdaterService.relaunchInstalledBuild`): one helper per app. A repeat relaunch while the
    /// quit is under way (a stalled quit, a second click) gets the helper already waiting, so one quit reopens one app
    /// and the refused quit's hook (one slot, the latest wins) still ends it.
    static func starter(bundle: URL) -> () -> Process? {
        let running = RunningHelper()
        return {
            if let helper = running.process, helper.isRunning { return helper }
            running.process = start(bundle: bundle)
            return running.process
        }
    }

    private final class RunningHelper { var process: Process? }

    /// Starts the helper for this process; nil when it could not start (the app then stays). The caller quits next
    /// (``UpdaterService/relaunchKeepingSessions()``) and ends the helper if that quit is refused.
    static func start(bundle: URL) -> Process? {
        // main-actor-ok: one spawn of /bin/sh on the person's Restart click; the app quits next, so nothing is left to stall.
        let process = Process()
        let args = arguments(bundle: bundle, pid: getpid())
        process.executableURL = URL(fileURLWithPath: args[0])
        process.arguments = Array(args.dropFirst())
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return (try? process.run()) != nil ? process : nil
    }
}
