import CmuxNextCompat
@testable import CmuxNextDaemon
import Foundation
import Testing

/// The app's launch gate (cmux-daemon-launch-core `launch_gate.rs`, RFD 0112) through its Swift host.
/// 2026-12-06: a dev tool swapped an ad-hoc build over the Team-signed app's `bin/cmux`; the app
/// retried its launches in bursts for twelve minutes and showed "cmux's background service stopped"
/// while a daemon answered. Leo: "this shouldn't show + this shouldn't happen".
@Suite
struct LaunchGateTests {
    struct Refused: Error {}
    struct NotReady: Error {}

    /// A clock the test moves, in ms.
    final class Clock: Sendable {
        private let ms = Mutex<UInt64>(0)
        var now: UInt64 { ms.withLock { $0 } }
        func advance(_ by: UInt64) { ms.withLock { $0 += by } }
    }

    private static func tempExecutable(_ contents: String) throws -> (dir: URL, exe: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("launch-gate-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let exe = dir.appendingPathComponent("cmux")
        try install(contents, at: exe)
        return (dir, exe)
    }

    /// Writes `contents` aside and renames it over `exe` (a new file, as an installer or the dev tool does).
    private static func install(_ contents: String, at exe: URL) throws {
        let staged = exe.deletingLastPathComponent().appendingPathComponent("cmux.staged-\(UUID().uuidString.prefix(4))")
        try contents.write(to: staged, atomically: false, encoding: .utf8)
        _ = rename(staged.path, exe.path)
    }

    @Test func executableIdentityFollowsSymlinksAndHandlesMissingFiles() throws {
        let (dir, exe) = try Self.tempExecutable("build")
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.appendingPathComponent("acpmux")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: exe)
        let direct = try #require(LaunchGate.identity(of: exe))
        let linked = try #require(LaunchGate.identity(of: link))
        #expect(NSDictionary(dictionary: direct).isEqual(to: linked))
        try Self.install("next build", at: exe)
        let replaced = try #require(LaunchGate.identity(of: link))
        #expect(!NSDictionary(dictionary: direct).isEqual(to: replaced))
        try FileManager.default.removeItem(at: exe)
        #expect(LaunchGate.identity(of: link) == nil)
    }

    @Test func aFailedLaunchWaitsItsBackoffHoweverOftenItIsAsked() async throws {
        let (dir, exe) = try Self.tempExecutable("build")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = Clock()
        let gate = LaunchGate(nowMs: { clock.now }, sleep: { _ in })
        var held = 0
        // Asked every 50 ms for 10 s, every launch failing as a transient failure does.
        for _ in 0..<200 {
            do {
                _ = try await gate.run(executable: exe, waits: false, classify: { _ in .transient }) { () async throws -> Int in
                    throw NotReady()
                }
            } catch is LaunchGate.Held {
                held += 1
            } catch {}
            clock.advance(50)
        }
        // 1 s, 2 s, 4 s spacing: launches at 0, 1, 3 and 7 s.
        #expect(gate.launches == 4, "launches in 10 s: \(gate.launches)")
        #expect(held == 196)
        #expect(gate.failedInARow == 4)
        #expect(LaunchGate.backoffMs(failedInARow: 1) == 1_000)
        #expect(LaunchGate.backoffMs(failedInARow: 20) == 60_000)
    }

    @Test func aWaitingCallerSleepsOutTheBackoffThenLaunches() async throws {
        let (dir, exe) = try Self.tempExecutable("build")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = Clock()
        let slept = Mutex<[Duration]>([])
        let gate = LaunchGate(nowMs: { clock.now }, sleep: { wait in
            slept.withLock { $0.append(wait) }
            clock.advance(UInt64(wait / .milliseconds(1)))
        })
        _ = try? await gate.run(executable: exe, waits: true, classify: { _ in .transient }) { () async throws -> Int in throw NotReady() }
        let value = try await gate.run(executable: exe, waits: true, classify: { _ in .transient }) { 7 }
        #expect(value == 7)
        #expect(slept.withLock { $0 } == [.milliseconds(1_000)])
        #expect(gate.failedInARow == 0, "a launch that worked ends the backoff")
    }

    @Test func oneLaunchPerSocketAtATime() async throws {
        let (dir, exe) = try Self.tempExecutable("build")
        defer { try? FileManager.default.removeItem(at: dir) }
        let gate = LaunchGate(nowMs: { 0 }, sleep: { _ in })
        let running = Mutex(0)
        let most = Mutex(0)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    _ = try? await gate.run(executable: exe, waits: true, classify: { _ in .transient }) { () async throws -> Int in
                        let now = running.withLock { $0 += 1; return $0 }
                        most.withLock { $0 = max($0, now) }
                        try await Task.sleep(for: .milliseconds(20))
                        running.withLock { $0 -= 1 }
                        return 1
                    }
                }
            }
        }
        #expect(most.withLock { $0 } == 1, "launches at once: \(most.withLock { $0 })")
    }

    @Test func anUntrustedExecutableIsTriedAgainOnlyWhenItsFileChanges() async throws {
        let (dir, exe) = try Self.tempExecutable("ad-hoc build")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = Clock()
        let gate = LaunchGate(nowMs: { clock.now }, sleep: { _ in })
        let checks = Mutex(0)
        let launch: () async throws -> Int = {
            checks.withLock { $0 += 1 }
            throw Refused()
        }
        for _ in 0..<100 {
            await #expect(throws: (any Error).self) {
                try await gate.run(executable: exe, waits: true, classify: { _ in .untrusted }, launch)
            }
            clock.advance(60_000)
        }
        #expect(checks.withLock { $0 } == 1, "an unchanged untrusted file was checked \(checks.withLock { $0 }) times")
        try Self.install("team-signed build", at: exe)
        let value = try await gate.run(executable: exe, waits: true, classify: { _ in .untrusted }) { 1 }
        #expect(value == 1)
    }

    @Test func noNoticeWhileADaemonAnswersOrRetriesCanStillSucceed() {
        // A daemon answers on the socket: nothing, whatever failed and for however long.
        for failure in [LaunchGate.Failure.failed, .untrusted, .diskFull, .transient] {
            #expect(LaunchGate.notice(failure, failedInARow: 500, failingFor: .seconds(3_600), socketAnswers: true) == .none)
        }
        // Transient failures (another owner's state, an owner restarting): never.
        #expect(LaunchGate.notice(.transient, failedInARow: 500, failingFor: .seconds(3_600), socketAnswers: false) == .none)
        // Others: not inside their window.
        #expect(LaunchGate.notice(.failed, failedInARow: 2, failingFor: .seconds(600), socketAnswers: false) == .none)
        #expect(LaunchGate.notice(.failed, failedInARow: 3, failingFor: .seconds(119), socketAnswers: false) == .none)
        #expect(LaunchGate.notice(.failed, failedInARow: 3, failingFor: .seconds(120), socketAnswers: false) == .down)
        #expect(LaunchGate.notice(.untrusted, failedInARow: 1, failingFor: .seconds(9), socketAnswers: false) == .none)
        #expect(LaunchGate.notice(.untrusted, failedInARow: 1, failingFor: .seconds(10), socketAnswers: false) == .untrusted)
        #expect(LaunchGate.notice(.diskFull, failedInARow: 1, failingFor: .zero, socketAnswers: false) == .diskFull)
    }

    @Test func theIncidentsEnsureFailuresAreTransient() {
        let differentState = DaemonError.launchFailed(#"exit 1: {"code":"server.different_state","details":{},"message":"the session's running owner serves another state directory","retryable":false}"#)
        #expect(LaunchGate.classify(ensure: differentState) == .transient)
        let unavailable = DaemonError.launchFailed(#"exit 3: {"code":"server.unavailable","details":{},"retryable":false}"#)
        #expect(LaunchGate.classify(ensure: unavailable) == .transient)
        #expect(LaunchGate.classify(ensure: DaemonError.sessionRestoreTimedOut("still restoring")) == .transient)
        #expect(LaunchGate.classify(ensure: DaemonError.launchFailed(#"exit 3: {"code":"server.spawn_failed"}"#)) == .failed)
        #expect(LaunchGate.classify(acpmux: "untrustedExecutable") == .untrusted)
    }

    /// The incident through the gate: a launcher whose callers ask every 20 ms, its executable a temp
    /// file swapped for an untrusted build and then back. Launches per second stay bounded, nothing is
    /// drawn but the reinstall words, and the daemon is back on the first ask after the trusted file returns.
    @Test func swappingTheExecutableUnderARunningLauncherStaysBoundedAndQuiet() async throws {
        let trusted = "team-signed build"
        let (dir, exe) = try Self.tempExecutable(trusted)
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = Clock()
        let gate = LaunchGate(nowMs: { clock.now }, sleep: { _ in })
        var launchesBySecond: [UInt64: Int] = [:]
        var up = false
        var backAt: UInt64?
        let tick: UInt64 = 20
        let swapAt: UInt64 = 1_000
        let returnAt: UInt64 = 12 * 60_000
        while clock.now < returnAt + 5_000 {
            let now = clock.now
            if now == swapAt { try Self.install("ad-hoc build", at: exe); up = false }
            if now == returnAt { try Self.install(trusted, at: exe) }
            if !up {
                do {
                    try await gate.run(executable: exe, waits: false, classify: { $0 is Refused ? .untrusted : .transient }) {
                        launchesBySecond[now / 1_000, default: 0] += 1
                        let contents = try String(contentsOf: exe, encoding: .utf8)
                        guard contents == trusted else { throw Refused() }
                        guard now >= returnAt else { throw NotReady() }
                    }
                    up = true
                    backAt = now
                } catch {}
            }
            let notice = gate.notice(socketAnswers: false)
            #expect(notice == .none || notice == .untrusted, "at \(now) ms the notice was \(notice)")
            #expect(gate.notice(socketAnswers: true) == .none)
            clock.advance(tick)
        }
        let busiest = launchesBySecond.values.max() ?? 0
        #expect(busiest <= 1, "launches in one second: \(busiest)")
        #expect(launchesBySecond.values.reduce(0, +) <= 4, "launches in 12 minutes: \(launchesBySecond)")
        let back = try #require(backAt, "the daemon never came back after the trusted file returned")
        #expect(back - returnAt <= tick)
    }
}
