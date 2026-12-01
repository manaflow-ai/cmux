import Darwin
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Regression tests for the `person.enroll_unavailable` daemon restart loop:
/// when an ad-hoc `bin/cmux` was placed inside a Team-signed app bundle, every `_acpmux/person_enroll`
/// failed with `person.enroll_unavailable` and the app stopped and restarted the daemon every ~20 s
/// forever. The app now backs off handoffs on `person.enroll_unavailable` (and skips handoffs
/// altogether when a Team-signed app's on-disk executable is untrusted) and surfaces one
/// non-transient error instead of restarting in a loop.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct AcpmuxEnrollUnavailableBackoffTests {
    /// Fake Unix-socket acpmux that answers `_acpmux/status`, `_acpmux/shutdown`, and
    /// `_acpmux/person_enroll` (returning `person.enroll_unavailable` while `unavailable` is true).
    private nonisolated final class FakeEnrollDaemon: @unchecked Sendable {
        private let descriptor: Int32
        private let path: String
        private let lock = NSLock()
        private var recorded: [String] = []
        private var unavailableState: Bool
        private var pidState: Int32
        private let homePath: String

        var methods: [String] { lock.withLock { recorded } }
        var shutdownCount: Int { lock.withLock { recorded.filter { $0 == "_acpmux/shutdown" }.count } }

        func setUnavailable(_ unavailable: Bool) { lock.withLock { unavailableState = unavailable } }
        func setPID(_ pid: Int32) { lock.withLock { pidState = pid } }

        init(socketPath: String, home: String, pid: Int32, unavailable: Bool = true) throws {
            path = socketPath
            homePath = home
            pidState = pid
            unavailableState = unavailable
            descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { buffer in
                buffer.copyBytes(from: socketPath.utf8)
                buffer[socketPath.utf8.count] = 0
            }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0, listen(descriptor, 16) == 0 else { throw POSIXError(.EADDRINUSE) }
            let listener = descriptor
            Thread.detachNewThread { [self] in
                while true {
                    let client = accept(listener, nil, nil)
                    guard client >= 0 else { return }
                    Thread.detachNewThread { [self] in self.serve(client) }
                }
            }
        }

        private func serve(_ client: Int32) {
            defer { close(client) }
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = recv(client, &chunk, chunk.count, 0)
                guard count > 0 else { return }
                buffer += Data(chunk[0..<count])
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[buffer.startIndex..<newline])
                    buffer.removeSubrange(buffer.startIndex...newline)
                    guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          let id = object["id"] else { continue }
                    let method = object["method"] as? String ?? ""
                    let (isUnavailable, pid) = lock.withLock { () -> (Bool, Int32) in
                        recorded.append(method)
                        return (unavailableState, pidState)
                    }
                    let reply: [String: Any]
                    if method == "_acpmux/person_enroll" && isUnavailable {
                        reply = [
                            "jsonrpc": "2.0",
                            "id": id,
                            "error": [
                                "code": -32000,
                                "message": "this daemon cannot verify the app and has another person key",
                                "data": ["reason": AcpmuxPersonKey.enrollUnavailable],
                            ],
                        ]
                    } else if method == "_acpmux/person_enroll" {
                        reply = ["jsonrpc": "2.0", "id": id, "result": ["enrolled": true, "via": "signature"]]
                    } else {
                        reply = [
                            "jsonrpc": "2.0",
                            "id": id,
                            "result": [
                                "webUrl": "ws://127.0.0.1:9/?token=t",
                                "pid": Int(pid),
                                "build": "test",
                                "agentHosts": true,
                                "home": homePath,
                            ],
                        ]
                    }
                    guard var data = try? JSONSerialization.data(withJSONObject: reply) else { continue }
                    data.append(0x0A)
                    _ = data.withUnsafeBytes { send(client, $0.baseAddress, data.count, 0) }
                }
            }
        }

        func stop() {
            shutdown(descriptor, SHUT_RDWR)
            close(descriptor)
            unlink(path)
        }
    }

    private static var ownExecutable: URL {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        _ = proc_pidpath(getpid(), &buffer, UInt32(buffer.count))
        return URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath()
    }

    /// Spawns `/usr/bin/true` and waits for it so we get a guaranteed-exited pid (so
    /// `AgentPaneProcessExit` resolves immediately without waiting 15 s).
    private static func exitedPID() throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        let pid = process.processIdentifier
        process.waitUntilExit()
        return pid
    }

    private static func makeHome() throws -> URL {
        let home = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("eub-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: home.appendingPathComponent("daemon.log").path, contents: Data())
        return home
    }

    private nonisolated final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: ContinuousClock.Instant
        init(_ start: ContinuousClock.Instant = .now) { current = start }
        func now() -> ContinuousClock.Instant { lock.withLock { current } }
        func advance(by duration: Duration) { lock.withLock { current = current + duration } }
    }

    @Test func repeatedEnrollUnavailableBacksOffInsteadOfRestartingInALoop() async throws {
        let home = try Self.makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let socketPath = home.appendingPathComponent("acpmux.sock").path
        defer { AcpmuxPersonKey.resetEnrollUnavailableBackoff(for: socketPath) }
        let environment = AcpmuxEnvironment(executable: Self.ownExecutable, home: home, socketPath: socketPath,
                                            daemonArguments: [], childEnvironment: [:])
        let pid1 = try Self.exitedPID()
        let pid2 = try Self.exitedPID()
        let pid3 = try Self.exitedPID()
        let pid4 = try Self.exitedPID()
        let pid5 = try Self.exitedPID()
        let pid6 = try Self.exitedPID()
        let daemon = try FakeEnrollDaemon(socketPath: socketPath, home: home.path, pid: pid1, unavailable: true)
        defer { daemon.stop() }

        let clock = TestClock()
        let delays: [Duration] = [.seconds(30), .seconds(60)]
        let status = { (pid: Int32) in AcpmuxStatus(["pid": NSNumber(value: pid), "agentHosts": true, "home": home.path]) }

        // 1st failure: allows one handoff and sets a 30 s backoff window.
        let first = await AcpmuxPersonKey.enrollOutcome(status(pid1), environment: environment,
                                                        backoffDelays: delays, now: { clock.now() },
                                                        executableTrusted: { _ in true })
        #expect(first == .handedOff)
        #expect(daemon.shutdownCount == 1)

        // 2nd and 3rd failures (new pids) within 30 s: backed off, ZERO additional shutdowns.
        clock.advance(by: .seconds(5))
        let second = await AcpmuxPersonKey.enrollOutcome(status(pid2), environment: environment,
                                                         backoffDelays: delays, now: { clock.now() },
                                                         executableTrusted: { _ in true })
        #expect(second == .enrollUnavailable)
        #expect(daemon.shutdownCount == 1)

        clock.advance(by: .seconds(15))
        let third = await AcpmuxPersonKey.enrollOutcome(status(pid3), environment: environment,
                                                        backoffDelays: delays, now: { clock.now() },
                                                        executableTrusted: { _ in true })
        #expect(third == .enrollUnavailable)
        #expect(daemon.shutdownCount == 1)

        // Past the 30 s window: allows one retry and doubles the backoff window to 60 s.
        clock.advance(by: .seconds(11))
        let fourth = await AcpmuxPersonKey.enrollOutcome(status(pid4), environment: environment,
                                                         backoffDelays: delays, now: { clock.now() },
                                                         executableTrusted: { _ in true })
        #expect(fourth == .handedOff)
        #expect(daemon.shutdownCount == 2)

        // 40 s later is still inside the 60 s window: suppressed.
        clock.advance(by: .seconds(40))
        let fifth = await AcpmuxPersonKey.enrollOutcome(status(pid5), environment: environment,
                                                        backoffDelays: delays, now: { clock.now() },
                                                        executableTrusted: { _ in true })
        #expect(fifth == .enrollUnavailable)
        #expect(daemon.shutdownCount == 2)

        // Once enroll succeeds (`.delivered`), backoff resets so a later real failure can hand off.
        daemon.setUnavailable(false)
        let delivered = await AcpmuxPersonKey.enrollOutcome(status(pid5), environment: environment,
                                                            backoffDelays: delays, now: { clock.now() },
                                                            executableTrusted: { _ in true })
        #expect(delivered == .delivered)

        daemon.setUnavailable(true)
        let afterReset = await AcpmuxPersonKey.enrollOutcome(status(pid6), environment: environment,
                                                             backoffDelays: delays, now: { clock.now() },
                                                             executableTrusted: { _ in true })
        #expect(afterReset == .handedOff)
        #expect(daemon.shutdownCount == 3)
    }

    @Test func teamSignedAppWithUntrustedExecutableNeverHandsOffOnEnrollUnavailable() async throws {
        let home = try Self.makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let socketPath = home.appendingPathComponent("acpmux.sock").path
        defer { AcpmuxPersonKey.resetEnrollUnavailableBackoff(for: socketPath) }
        var environment = AcpmuxEnvironment(executable: Self.ownExecutable, home: home, socketPath: socketPath,
                                            daemonArguments: [], childEnvironment: [:])
        environment.passesPersonKeyAtSpawn = false
        let pid = try Self.exitedPID()
        let daemon = try FakeEnrollDaemon(socketPath: socketPath, home: home.path, pid: pid, unavailable: true)
        defer { daemon.stop() }

        let status = AcpmuxStatus(["pid": NSNumber(value: pid), "agentHosts": true, "home": home.path])
        let outcome = await AcpmuxPersonKey.enrollOutcome(status, environment: environment,
                                                          executableTrusted: { _ in false })
        #expect(outcome == .enrollUnavailable)
        #expect(daemon.shutdownCount == 0, "an untrusted binary in a Team-signed app must never trigger a daemon restart")
    }

    @Test func hostSurfacesOneNonTransientErrorInsteadOfLoopingOnEnrollUnavailable() async throws {
        let home = try Self.makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let socketPath = home.appendingPathComponent("acpmux.sock").path
        defer { AcpmuxPersonKey.resetEnrollUnavailableBackoff(for: socketPath) }
        let environment = AcpmuxEnvironment(executable: Self.ownExecutable, home: home, socketPath: socketPath,
                                            daemonArguments: [], childEnvironment: [:])
        let pid1 = try Self.exitedPID()
        let pid2 = try Self.exitedPID()
        let daemon = try FakeEnrollDaemon(socketPath: socketPath, home: home.path, pid: pid1, unavailable: true)
        defer { daemon.stop() }

        // Put the socket into the enroll_unavailable backoff window (simulating a daemon that
        // already restarted once and still returns person.enroll_unavailable).
        let primed = await AcpmuxPersonKey.enrollOutcome(
            AcpmuxStatus(["pid": NSNumber(value: pid1), "agentHosts": true, "home": home.path]),
            environment: environment,
            executableTrusted: { _ in true }
        )
        #expect(primed == .handedOff)
        #expect(daemon.shutdownCount == 1)

        daemon.setPID(pid2)
        let host = AcpmuxHost(daemons: AcpmuxLocalDaemons(), environment: environment)
        for _ in 0..<2 {
            var caught: AgentPaneHostError?
            do {
                try await host.prewarm()
            } catch let error as AgentPaneHostError {
                caught = error
            }
            #expect(caught == .daemonFailed(logPath: environment.logPath, cause: .refused(AcpmuxHost.enrollUnavailableReason)))
            #expect(caught?.isTransient == false, "the pane must surface one error and stop auto-retrying")
        }
        #expect(daemon.shutdownCount == 1, "backed-off lookups must not stop or restart the daemon again")
        let logText = try String(contentsOfFile: environment.logPath, encoding: .utf8)
        let errorLines = logText.split(separator: "\n").filter { $0.contains("person.enroll_unavailable") }
        #expect(errorLines.count == 1, "the failure log records one error per process, got: \(logText)")
    }
}
