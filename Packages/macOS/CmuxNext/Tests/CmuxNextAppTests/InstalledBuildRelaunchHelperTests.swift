import Foundation
@testable import CmuxNextUpdater
import Testing

/// `cmux app relaunch` under load (ask-eb1048cc7e, Leo 2026-12-04: "it isnt restarting the gui coordinators still say
/// \"Reconnecting to cosmic-gray...\""): NIGHTLY accepted the relaunch on a Mac at load ~250 with swap full, and its
/// quit never started. These run the helper's own script, with `printf` in place of `/usr/bin/open`, against a
/// stand-in app that never quits on its own (only a SIGTERM ends it, as `QuitSignal` does), while every core spins.
@Suite(.serialized) struct InstalledBuildRelaunchHelperTests {
    /// Busy loops on every core, twice over, for the length of `body`: the load the relaunch failed under.
    private static func underLoad<T>(_ body: () throws -> T) throws -> T {
        let spinners = (0..<(ProcessInfo.processInfo.activeProcessorCount * 2)).compactMap { _ -> Process? in
            let spin = Process()
            spin.executableURL = URL(fileURLWithPath: "/usr/bin/yes")
            spin.standardOutput = FileHandle.nullDevice
            return (try? spin.run()) != nil ? spin : nil
        }
        defer { for spin in spinners where spin.isRunning { spin.terminate() } }
        #expect(!spinners.isEmpty)
        return try body()
    }

    /// An app whose quit never starts: it ignores everything but SIGTERM.
    private static func stuckApp() throws -> Process {
        let app = Process()
        app.executableURL = URL(fileURLWithPath: "/bin/sh")
        app.arguments = ["-c", #"trap 'exit 0' TERM; while :; do /bin/sleep 0.05; done"#]
        try app.run()
        return app
    }

    /// The helper's argv for `pid`, with `open` printed instead of run and `maxTicks` in place of two minutes.
    private static func helper(pid: pid_t, signalAfterTicks: Int, maxTicks: Int) -> [String] {
        let bundle = URL(fileURLWithPath: "/Applications/cmux NIGHTLY.app")
        var argv = InstalledBuildRelaunch.arguments(bundle: bundle, pid: pid, signalAfterTicks: signalAfterTicks, openOptions: [])
        argv[2] = argv[2].replacingOccurrences(of: "exec /usr/bin/open", with: #"exec /usr/bin/printf '%s\n' /usr/bin/open"#)
        argv[5] = String(maxTicks)
        return argv
    }

    /// Before: the helper only waited, so an app that never quit stayed up and nothing reopened.
    @Test func aHelperThatOnlyWaitsLeavesAStuckAppUp() throws {
        let app = try Self.stuckApp()
        defer { if app.isRunning { app.terminate() } }
        let opened = try Self.underLoad { try RelaunchHomeShell.run(Self.helper(pid: app.processIdentifier, signalAfterTicks: 0, maxTicks: 15)) }
        #expect(opened.isEmpty)
        #expect(app.isRunning)
    }

    /// After: the command's helper asks the stuck app to quit (SIGTERM, keep sessions) and opens the bundle, under load,
    /// well inside the two minutes it waits.
    @Test func theCommandsHelperEndsAStuckAppAndReopensUnderLoad() throws {
        let app = try Self.stuckApp()
        defer { if app.isRunning { app.terminate() } }
        let started = ContinuousClock.now
        let opened = try Self.underLoad {
            try RelaunchHomeShell.run(Self.helper(pid: app.processIdentifier, signalAfterTicks: 10, maxTicks: InstalledBuildRelaunch.maxTicks))
        }
        let took = ContinuousClock.now - started
        #expect(opened == ["/usr/bin/open", "/Applications/cmux NIGHTLY.app"])
        app.waitUntilExit()
        #expect(app.terminationReason == .exit && app.terminationStatus == 0, "the app quit on SIGTERM, never a kill")
        #expect(took < .seconds(30), "took \(took)")
    }

    /// An app that quits on its own is never signalled: the helper opens the bundle as before.
    @Test func anAppThatQuitsGetsNoSignal() throws {
        let app = Process()
        app.executableURL = URL(fileURLWithPath: "/bin/sh")
        app.arguments = ["-c", #"trap 'exit 3' TERM; /bin/sleep 0.5"#]
        try app.run()
        let opened = try RelaunchHomeShell.run(Self.helper(pid: app.processIdentifier, signalAfterTicks: 20, maxTicks: 100))
        app.waitUntilExit()
        #expect(opened == ["/usr/bin/open", "/Applications/cmux NIGHTLY.app"])
        #expect(app.terminationStatus == 0)
    }

    /// The command's wait before its SIGTERM covers every bounded step of a quit that did start.
    @Test func theCommandWaitsPastAStartedQuitsBounds() {
        let seconds = Double(InstalledBuildRelaunch.commandSignalTicks) / 5
        #expect(seconds >= 0.3 + 0.7 + 10 + 4)
        #expect(seconds <= 20)
        #expect(InstalledBuildRelaunch.commandSignalTicks < InstalledBuildRelaunch.maxTicks)
    }
}
