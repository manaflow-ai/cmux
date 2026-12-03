import Darwin
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A daemon that holds another launch's person key and cannot check this app
/// (`person.enroll_unavailable`). 2026-12-01: a signed nightly app stopped the daemon of its own
/// home about every 20 s for minutes at a time, reason "person key: acpmux has another launch's
/// person key". A signed app starts its daemon with no
/// spawn key, so each new daemon of the same executable refused the same way and was stopped in
/// turn: live turns were cut and deliveries wedged. A key mismatch must never stop a daemon the
/// app cannot replace with one that takes its key.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct AcpmuxPersonKeyMismatchTests {
    @Test func aSignedAppNeverHandsOffForAnotherKey() {
        AcpmuxPersonKey.resetAnotherKeyHandOffs()
        let socket = "/tmp/pkm-\(UUID().uuidString.prefix(8)).sock"
        for _ in 0..<5 {
            #expect(!AcpmuxPersonKey.handsOffAnotherKey(passesKeyAtSpawn: false, socketPath: socket),
                    "a signed app stopped a daemon whose replacement would refuse its key the same way")
        }
    }

    @Test func anUnsignedAppHandsOffOncePerSpacing() {
        AcpmuxPersonKey.resetAnotherKeyHandOffs()
        let socket = "/tmp/pkm-\(UUID().uuidString.prefix(8)).sock"
        let start = ContinuousClock.now
        #expect(AcpmuxPersonKey.handsOffAnotherKey(passesKeyAtSpawn: true, socketPath: socket, now: start))
        // Two DEV launches on one home: the other one's daemon a few seconds later is not stopped again.
        #expect(!AcpmuxPersonKey.handsOffAnotherKey(passesKeyAtSpawn: true, socketPath: socket, now: start + .seconds(20)))
        #expect(!AcpmuxPersonKey.handsOffAnotherKey(passesKeyAtSpawn: true, socketPath: socket,
                                                    now: start + AcpmuxPersonKey.anotherKeyHandOffSpacing - .seconds(1)))
        #expect(AcpmuxPersonKey.handsOffAnotherKey(passesKeyAtSpawn: true, socketPath: socket,
                                                   now: start + AcpmuxPersonKey.anotherKeyHandOffSpacing))
        // Another socket keeps its own spacing.
        #expect(AcpmuxPersonKey.handsOffAnotherKey(passesKeyAtSpawn: true, socketPath: socket + ".other",
                                                   now: start + .seconds(20)))
    }

    /// The real path: an unsigned daemon of this app's executable with no key of this launch, and
    /// an app that passes no key at spawn (a Team-signed one). The enroll is refused, and the daemon
    /// keeps running: before the fix the app stopped it ("handing it off").
    @Test(.enabled(if: SameTreeAcpmuxBinary.url != nil, "needs the same-tree acpmux"))
    func aSignedAppKeepsADaemonThatRefusesItsKey() async throws {
        AcpmuxPersonKey.resetAnotherKeyHandOffs()
        let binary = try #require(SameTreeAcpmuxBinary.url)
        let root = URL(fileURLWithPath: "/tmp/pkm-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let socket = home.appendingPathComponent("s.sock").path
        let ready = root.appendingPathComponent("ready").path
        for directory in [bin, home] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let executable = bin.appendingPathComponent("acpmux")
        try FileManager.default.copyItem(at: binary, to: executable)
        var environment = try #require(AcpmuxEnvironment.resolve(
            build: nil, bundledBinDirectory: bin,
            environment: ["ACPMUX_HOME": home.path, "ACPMUX_SOCKET": socket],
            executableOverride: nil
        ))
        environment.passesPersonKeyAtSpawn = false
        defer { try? FileManager.default.removeItem(at: root) }

        // Started as another client would: no key from this launch.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "exec '\(executable.path)' daemon run --ready-fd 5 5>'\(ready)' </dev/null >/dev/null 2>&1"]
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["ACPMUX_HOME": home.path, "ACPMUX_SOCKET": socket]) { $1 }
        try process.run()
        let deadline = ContinuousClock.now + .seconds(30)
        // wakeup-allow: bounded wait (30 s) for the test's own daemon to write its ready line.
        while (try? Data(contentsOf: URL(fileURLWithPath: ready)))?.isEmpty ?? true, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let status = try await AcpmuxStatusClient.status(socketPath: socket, deadline: .seconds(15))
        let pid = try #require(status.pid)

        let outcome = await AcpmuxPersonKey.enrollOutcome(status, environment: environment, retryDelays: [])
        // wakeup-allow: a short settle so a stop the enroll asked for has landed before the check.
        try? await Task.sleep(for: .seconds(1))
        let alive = kill(pid, 0) == 0

        _ = try? await AcpmuxStatusClient.shutdown(socketPath: socket, home: home, reason: "test", deadline: .seconds(10))
        let end = ContinuousClock.now + .seconds(10)
        // wakeup-allow: bounded wait (10 s) for the test's own daemon to exit after its shutdown.
        while kill(pid, 0) == 0, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(50)) }
        if kill(pid, 0) == 0 { kill(pid, SIGKILL) }

        #expect(outcome == .refused, "enroll came to \(outcome)")
        #expect(alive, "the app stopped a daemon over another launch's person key though a daemon it starts would refuse the same way")
    }
}
