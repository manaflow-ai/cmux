import Darwin
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Two DEV launches of one bundle (try5, 2026-12-01: pids 10117 and 32922, both allowed by
/// `SingleInstanceGuard`) restarted their acpmux 267 times between 21:22:40 and 21:29:37. Each DEV
/// daemon holds the key of the launch that started it, so each launch's lookup found the other's
/// daemon refusing its key (`person.enroll_unavailable`), handed it off and started its own; the
/// "once per pid" guard never held, as every new daemon has a new pid. Now the newest launch keeps
/// the daemon and an older one stops asking (`supervisor.ownerApp`), and whatever a guard misses,
/// one launch stops a home's daemon by itself at most five times in ten minutes.
///
/// Each test plays this app launch against real daemons of the same-tree acpmux that "another
/// launch" started: run as the launcher runs them, with their own spawn key on `--person-key-fd`;
/// the last one plays a daemon that keeps dying on its own, which one launch starts at most ten
/// times in ten minutes.
@Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeAcpmuxBinary.url != nil, "needs the same-tree cmux-tui"))
struct AcpmuxHandOffLoopTests {
    struct Fixture {
        let root: URL
        let home: URL
        let socket: String
        var environment: AcpmuxEnvironment

        init() throws {
            let binary = try #require(SameTreeAcpmuxBinary.url)
            root = URL(fileURLWithPath: "/tmp/ahl-\(UUID().uuidString.prefix(8))", isDirectory: true)
            let bin = root.appendingPathComponent("bin", isDirectory: true)
            home = root.appendingPathComponent("home", isDirectory: true)
            socket = home.appendingPathComponent("s.sock").path
            for directory in [bin, home] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            // At the bundled path: the server peer check takes only the acpmux this app runs.
            try FileManager.default.copyItem(at: binary, to: bin.appendingPathComponent("acpmux"))
            environment = try #require(AcpmuxEnvironment.resolve(
                build: nil, bundledBinDirectory: bin,
                environment: ["ACPMUX_HOME": home.path, "ACPMUX_SOCKET": socket],
                executableOverride: nil
            ))
            // A DEV build: the daemon takes its key at spawn, never by enroll.
            environment.passesPersonKeyAtSpawn = true
        }

        /// Starts a DEV daemon as another launch's would be started: the environment this app's
        /// launcher gives it, a spawn key this launch never saw, and `owner` as its app
        /// (`ACPMUX_OWNER_APP_PID`; nil: no app, as a daemon the CLI starts). Returns its pid.
        func startOtherLaunchesDaemon(owner: pid_t?) async throws -> Int32 {
            let keyFile = root.appendingPathComponent("other-key-\(UUID().uuidString.prefix(6))")
            try (AcpmuxPersonKey.newKey() + "\n").write(to: keyFile, atomically: true, encoding: .utf8)
            var variables = AcpmuxDaemonLauncher.spawnEnvironment(environment, inherited: ProcessInfo.processInfo.environment)
            variables[AcpmuxDaemonLauncher.ownerAppPidKey] = owner.map { String($0) }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", #"set -m; "$0" daemon run --ready-fd 3 --person-key-fd 4 4<"$1" 3>&1 1>>"$2" 2>&1 </dev/null &"#,
                                 environment.executable.path, keyFile.path, environment.logPath]
            process.environment = variables
            let ready = Pipe()
            process.standardOutput = ready
            process.standardError = FileHandle.nullDevice
            try process.run()
            let line = try await AgentPaneLineReader(handle: ready.fileHandleForReading).firstLine()
            process.waitUntilExit()
            return try #require(AcpmuxReadyLine.parse(line)?.pid, "no ready line: \(line)\n\(log())")
        }

        /// The pid of the daemon that answers now.
        func servingPid() async -> Int32? {
            try? await AcpmuxStatusClient.status(socketPath: socket, deadline: .seconds(15)).pid
        }

        /// Stops the daemon that answers now (as the other launch, not through this launch's
        /// handoff) and waits for it to exit.
        func stopServing() async {
            guard let pid = await servingPid() else { return }
            _ = try? await AcpmuxStatusClient.shutdown(socketPath: socket, home: home, reason: "test", deadline: .seconds(10))
            if await !AgentPaneProcessExit(pid: pid).event(within: .seconds(15)) { kill(pid, SIGKILL) }
        }

        /// Every stop the home's daemons counted today (`daemon.stops.json`, acpmux `supervision.rs`).
        func stops() -> Int {
            guard let data = try? Data(contentsOf: home.appendingPathComponent("daemon.stops.json")),
                  let ledger = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return 0 }
            return (ledger["stops"] as? NSNumber)?.intValue ?? 0
        }

        func log() -> String {
            (try? String(contentsOf: URL(fileURLWithPath: environment.logPath), encoding: .utf8))
                .map { $0.split(separator: "\n").suffix(30).joined(separator: "\n") } ?? "no daemon.log"
        }

        func remove() async {
            await stopServing()
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// A stand-in for a newer launch of the app: a process started after this one, alive until ended.
    private static func newerLaunch() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["600"]
        try process.run()
        return process
    }

    /// The older launch (this test process) finds the daemon a newer, running launch started: it
    /// leaves it running. Before, it handed it off and started its own, and the newer launch then
    /// did the same to it, for as long as both ran.
    @Test func anOlderLaunchLeavesANewerLaunchsDaemonRunning() async throws {
        let fixture = try Fixture()
        let newer = try Self.newerLaunch()
        var outcome: Result<Void, any Error> = .success(())
        let theirs = try await fixture.startOtherLaunchesDaemon(owner: newer.processIdentifier)
        do {
            try await AcpmuxHost(daemons: AcpmuxLocalDaemons(), environment: fixture.environment).prewarm()
        } catch {
            outcome = .failure(error)
        }
        let serving = await fixture.servingPid()
        let stops = fixture.stops()
        let log = fixture.log()
        await fixture.remove()
        newer.terminate()
        if case .failure(let error) = outcome {
            Issue.record("the lookup did not reach the newer launch's daemon: \(error)\n--- daemon.log\n\(log)")
        }
        #expect(serving == theirs, "the older launch handed off the newer launch's daemon (\(theirs) -> \(String(describing: serving)))\n--- daemon.log\n\(log)")
        #expect(stops == 0, "the home's daemon was stopped \(stops) times\n--- daemon.log\n\(log)")
    }

    /// Whatever a handoff's own guard misses, one launch stops a home's daemon by itself at most five
    /// times in ten minutes. Here another key holder that no app owns (as a CLI's daemon) takes the
    /// home back after each handoff: this launch hands the first five off, and leaves the sixth
    /// running. Before, it handed each one off.
    @Test func aLaunchHandsAHomesDaemonOffAtMostFiveTimesInTenMinutes() async throws {
        let fixture = try Fixture()
        let daemons = AcpmuxLocalDaemons()
        var handedOff = 0
        var kept: Int32?
        var failures: [String] = []
        for round in 1...6 {
            let theirs = try await fixture.startOtherLaunchesDaemon(owner: nil)
            do {
                // A new host per round, as each pane's lookup is a new one; one launch's `daemons`.
                try await AcpmuxHost(daemons: daemons, environment: fixture.environment).prewarm()
            } catch {
                failures.append("round \(round): \(error)")
            }
            let serving = await fixture.servingPid()
            if serving == theirs {
                kept = theirs
                break
            }
            handedOff += 1
            await fixture.stopServing()
        }
        let log = fixture.log()
        await fixture.remove()
        #expect(failures.isEmpty, "\(failures)\n--- daemon.log\n\(log)")
        #expect(handedOff == 5, "this launch handed the home's daemon off \(handedOff) times in a row\n--- daemon.log\n\(log)")
        #expect(kept != nil, "the sixth daemon was handed off too\n--- daemon.log\n\(log)")
    }

    /// Whatever ends a home's daemon (here a kill, as a crash), one launch starts it at most ten
    /// times in ten minutes; the eleventh lookup fails with the reason and starts nothing. Before,
    /// each lookup that found it gone started one more.
    @Test func aLaunchStartsAHomesDaemonAtMostTenTimesInTenMinutes() async throws {
        let fixture = try Fixture()
        let daemons = AcpmuxLocalDaemons()
        var started = 0
        var refusal: AcpmuxFailureCause?
        var others: [String] = []
        rounds: for _ in 1...11 {
            // A lookup that meets the killed daemon still exiting fails on its own; the pane asks
            // again, and so does this test (a few times), until a daemon answers or the cap refuses.
            for _ in 1...5 {
                do {
                    try await AcpmuxHost(daemons: daemons, environment: fixture.environment).prewarm()
                    break
                } catch AgentPaneHostError.daemonFailed(_, let cause) where Self.isRefused(cause) {
                    refusal = cause
                    break rounds
                } catch {
                    others.append(String(describing: error))
                }
            }
            guard let pid = await fixture.servingPid() else { break }
            started += 1
            kill(pid, SIGKILL)
            _ = await AgentPaneProcessExit(pid: pid).event(within: .seconds(15))
        }
        let serving = await fixture.servingPid()
        let log = fixture.log()
        await fixture.remove()
        #expect(started == 10, "this launch started the home's daemon \(started) times in a row; other failures: \(others)\n--- daemon.log\n\(log)")
        #expect(refusal != nil, "the eleventh lookup started a daemon too; other failures: \(others)\n--- daemon.log\n\(log)")
        #expect(serving == nil, "a daemon runs after the refused lookup: \(String(describing: serving))")
    }

    private static func isRefused(_ cause: AcpmuxFailureCause) -> Bool {
        if case .refused = cause { return true }
        return false
    }
}
