@testable import CmuxNextAgentPane
import Foundation
import Testing

struct AcpmuxVerifiedEndpointCacheTests {
    private static func env(_ socket: String = "/tmp/test.sock", exe: String = "/App/bin/acpmux") -> AcpmuxEnvironment {
        AcpmuxEnvironment(executable: URL(fileURLWithPath: exe),
                          home: URL(fileURLWithPath: "/tmp/home"),
                          socketPath: socket,
                          daemonArguments: [], childEnvironment: [:])
    }

    private static func status(pid: Int32, port: Int = 9999, token: String = "tok-1") -> AcpmuxStatus {
        AcpmuxStatus(webURL: "http://127.0.0.1:\(port)/?token=\(token)", pid: pid)
    }

    @Test func reusesVerifiedEndpointForSameLiveKernelProcessAndInvalidatesOnChange() throws {
        let cache = AcpmuxVerifiedEndpointCache()
        let environment = Self.env()
        let s1 = Self.status(pid: 42, port: 9999, token: "tok-1")
        let ep1 = try s1.endpoint()
        let procA = AcpmuxDaemonStop.Daemon(pid: 42, startSeconds: 100, startMicroseconds: 5, token: audit_token_t(val: (0, 0, 0, 0, 0, 42, 0, 1)))
        let procB = AcpmuxDaemonStop.Daemon(pid: 42, startSeconds: 200, startMicroseconds: 5, token: audit_token_t(val: (0, 0, 0, 0, 0, 42, 0, 2)))

        // Miss before store.
        #expect(cache.cached(for: s1, environment: environment, process: { _ in procA }) == nil)

        // Hit when pid, kernel start time, executable, and endpoint all match.
        cache.store(ep1, pid: 42, environment: environment, process: { _ in procA })
        #expect(cache.cached(for: s1, environment: environment, process: { _ in procA }) == ep1)

        // Miss on endpoint mismatch (e.g. different port/token).
        let sDiff = Self.status(pid: 42, port: 9998, token: "tok-2")
        #expect(cache.cached(for: sDiff, environment: environment, process: { _ in procA }) == nil)

        // Miss on PID reuse (different kernel start time).
        cache.store(ep1, pid: 42, environment: environment, process: { _ in procA })
        #expect(cache.cached(for: s1, environment: environment, process: { _ in procB }) == nil)

        // Miss on explicit invalidation (daemon handoff/restart).
        cache.store(ep1, pid: 42, environment: environment, process: { _ in procA })
        cache.invalidate(socketPath: environment.socketPath)
        #expect(cache.cached(for: s1, environment: environment, process: { _ in procA }) == nil)
    }
}
