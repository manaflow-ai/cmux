import CmuxNextCompat
import Darwin
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Quit Everything decides from acpmux's locks once the socket is gone or
/// refuses. A daemon the quit census saw and that is now gone, with no agent
/// host left, ended; a socket file nobody answers on with daemon.lock free
/// is no daemon. Neither is a failure, on the first attempt or on a Retry.
struct AcpmuxQuitProofTests {
    /// A short acpmux home (a socket path must fit in `sun_path`).
    private struct Home {
        let url: URL
        let environment: AcpmuxEnvironment
        var socket: String { environment.socketPath }

        init() throws {
            url = URL(fileURLWithPath: "/tmp", isDirectory: true)
                .appendingPathComponent("aqp-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: url.appendingPathComponent("hosts"), withIntermediateDirectories: true)
            environment = AcpmuxEnvironment(executable: URL(fileURLWithPath: "/usr/bin/false"), home: url,
                                            socketPath: url.appendingPathComponent("acpmux.sock").path,
                                            daemonArguments: [], childEnvironment: [:])
        }

        func remove() { try? FileManager.default.removeItem(at: url) }

        /// What a crashed daemon leaves: a bound socket file with no listener.
        func leaveStaleSocket() throws {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw Self.lastError() }
            defer { close(fd) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let path = Array(socket.utf8CString)
            guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
            withUnsafeMutableBytes(of: &address.sun_path) { buffer in
                path.withUnsafeBytes { buffer.copyMemory(from: $0) }
            }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0 else { throw Self.lastError() }
        }

        /// Holds daemon.lock the way a live (or shutting-down) daemon does.
        /// Returns the descriptor; closing it releases the lock.
        func holdDaemonLock() throws -> Int32 {
            let fd = open(url.appendingPathComponent("daemon.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Self.lastError() }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                let error = Self.lastError()
                close(fd)
                throw error
            }
            return fd
        }

        /// A running agent host as acpmux records it: its record under hosts/ (session, start nonce, pid) and
        /// the `.live` lock it holds while it runs. Returns the lock's descriptor; closing it is the host's end.
        func holdHostLock(_ session: String, pid: Int32) throws -> Int32 {
            let hosts = url.appendingPathComponent("hosts")
            let record: [String: Any] = ["session_id": session, "start_nonce": "n1", "host_pid": Int(pid)]
            try JSONSerialization.data(withJSONObject: record).write(to: hosts.appendingPathComponent("\(session).n1.json"))
            let fd = open(hosts.appendingPathComponent("\(session).n1.live").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Self.lastError() }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                let error = Self.lastError()
                close(fd)
                throw error
            }
            return fd
        }

        private static func lastError() -> POSIXError {
            POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// The proof's waits for a host's exit, counted (no clock, no real process). A host handed over as
    /// `leaving` (its pid and its lock) ends inside its wait, as one the daemon signalled last does; any
    /// other outlasts it.
    nonisolated final class HostExits: Sendable {
        let waited = Mutex<[Int32]>([])
        let leaving: Mutex<[Int32: Int32]>

        init(leaving: [Int32: Int32] = [:]) { self.leaving = Mutex(leaving) }

        func exited(_ pid: Int32) -> Bool {
            waited.withLock { $0.append(pid) }
            guard let lock = leaving.withLock({ $0.removeValue(forKey: pid) }) else { return false }
            close(lock)
            return true
        }
    }

    @Test func aStaleSocketWithAFreeLockIsNoDaemonOnEveryAttempt() async throws {
        let home = try Home()
        defer { home.remove() }
        try home.leaveStaleSocket()

        // The quit dialog's census (and the updater's once-a-second census) sees the socket file.
        _ = await AcpmuxQuit.census(home.environment)

        #expect(await AcpmuxQuit.endAgents(home.environment) == .noDaemon)
        _ = await AcpmuxQuit.census(home.environment)
        #expect(await AcpmuxQuit.endAgents(home.environment, waitForShutdown: true, within: .seconds(1)) == .noDaemon)
        #expect(await AcpmuxQuit.endAgents(home.environment, waitForShutdown: true, within: .seconds(1)) == .noDaemon)
    }

    @Test func aDaemonThatExitedAfterTheCensusEnded() async throws {
        let home = try Home()
        defer { home.remove() }
        try home.leaveStaleSocket()
        _ = await AcpmuxQuit.census(home.environment)

        // It shut down cleanly before Quit Everything: socket removed, daemon.lock free, no host.
        try FileManager.default.removeItem(atPath: home.socket)

        #expect(await AcpmuxQuit.endAgents(home.environment) == .ended)
        // The census sighting is spent: a later attempt with nothing seen is no daemon.
        #expect(await AcpmuxQuit.endAgents(home.environment, waitForShutdown: true, within: .seconds(1)) == .noDaemon)
    }

    @Test func aCensusedDaemonStillHoldingItsLockIsAShutdownInProgress() async throws {
        let home = try Home()
        defer { home.remove() }
        try home.leaveStaleSocket()
        _ = await AcpmuxQuit.census(home.environment)
        let lock = try home.holdDaemonLock()
        defer { close(lock) }
        try FileManager.default.removeItem(atPath: home.socket)

        #expect(await AcpmuxQuit.endAgents(home.environment) == .shutdownInProgress(pid: nil))
    }

    @Test func anUncensusedMissingSocketRemainsNoDaemon() async throws {
        let home = try Home()
        defer { home.remove() }

        #expect(await AcpmuxQuit.endAgents(home.environment) == .noDaemon)
    }

    /// A daemon that ends its agents exits at its own limit with the hosts it signalled last still
    /// holding their locks. Read at that instant they were "Agents still running: 3" of agents that
    /// were gone a moment later (a quit under load, 2026-12-09). Each gets one wait for its exit;
    /// the locks are read again after.
    @Test func hostsThatEndInsideTheirWaitAreNotAgentsStillRunning() async throws {
        let home = try Home()
        defer { home.remove() }
        let first = try home.holdHostLock("s1", pid: 4001), second = try home.holdHostLock("s2", pid: 4002)
        let exits = HostExits(leaving: [4001: first, 4002: second])

        let facts = await AcpmuxQuitProof.settled(home: home.url, chief: [], wait: .seconds(3)) { pid, _ in exits.exited(pid) }

        #expect(exits.waited.withLock { $0.sorted() } == [4001, 4002], "one wait for each host that held its lock")
        #expect(AcpmuxQuitProof.decide(facts, chief: [], daemonExited: true) == .ended)
    }

    /// The wait signals nothing and proves nothing: a host that outlasts it is an agent still running.
    @Test func aHostThatOutlastsItsWaitIsAnAgentStillRunning() async throws {
        let home = try Home()
        defer { home.remove() }
        let leaving = try home.holdHostLock("leaving", pid: 4001), staying = try home.holdHostLock("staying", pid: 4002)
        defer { close(staying) }
        let exits = HostExits(leaving: [4001: leaving])

        let facts = await AcpmuxQuitProof.settled(home: home.url, chief: [], wait: .seconds(3)) { pid, _ in exits.exited(pid) }

        #expect(exits.waited.withLock { $0.sorted() } == [4001, 4002])
        #expect(AcpmuxQuitProof.decide(facts, chief: [], daemonExited: true) == .agentsStillRunning(["staying"]))
    }

    /// The Home Chief's host is kept by the end, so the quit does not wait for an exit that is not coming.
    @Test func theKeptChiefsHostIsNotWaitedFor() async throws {
        let home = try Home()
        defer { home.remove() }
        let chief = try home.holdHostLock("chief-turn", pid: 4001)
        defer { close(chief) }
        let exits = HostExits()

        let facts = await AcpmuxQuitProof.settled(home: home.url, chief: ["chief-turn"], wait: .seconds(3)) { pid, _ in exits.exited(pid) }

        #expect(exits.waited.withLock { $0 }.isEmpty, "the kept Chief's host was waited for")
        #expect(AcpmuxQuitProof.decide(facts, chief: ["chief-turn"], daemonExited: true) == .ended)
    }

    /// While the daemon holds its lock the shutdown is in progress: that wait is the daemon's, not the hosts'.
    @Test func noHostIsWaitedForWhileTheDaemonHoldsItsLock() async throws {
        let home = try Home()
        defer { home.remove() }
        let daemon = try home.holdDaemonLock(), host = try home.holdHostLock("s1", pid: 4001)
        defer { close(daemon); close(host) }
        let exits = HostExits()

        let facts = await AcpmuxQuitProof.settled(home: home.url, chief: [], wait: .seconds(3)) { pid, _ in exits.exited(pid) }

        #expect(exits.waited.withLock { $0 }.isEmpty)
        #expect(AcpmuxQuitProof.decide(facts, chief: [], daemonExited: false) == .shutdownInProgress(pid: nil))
    }

    /// A host that ends takes its record with it. A record that was listed and is gone at the read (a link to
    /// nothing stands for it here) is no agent; one that is there and cannot be read (a folder) stays unknown,
    /// which is never success.
    @Test func aRecordGoneAtTheReadIsNoAgentAndOneThatCannotBeReadIsUnknown() async throws {
        let home = try Home()
        defer { home.remove() }
        let hosts = home.url.appendingPathComponent("hosts")
        let exits = HostExits()
        try FileManager.default.createSymbolicLink(atPath: hosts.appendingPathComponent("gone.n1.json").path,
                                                   withDestinationPath: hosts.appendingPathComponent("nothing").path)
        let gone = await AcpmuxQuitProof.settled(home: home.url, chief: [], wait: .seconds(3)) { pid, _ in exits.exited(pid) }
        #expect(AcpmuxQuitProof.decide(gone, chief: [], daemonExited: true) == .ended)

        try FileManager.default.createDirectory(at: hosts.appendingPathComponent("blocked.n1.json"), withIntermediateDirectories: false)
        let blocked = await AcpmuxQuitProof.settled(home: home.url, chief: [], wait: .seconds(3)) { pid, _ in exits.exited(pid) }
        #expect(blocked.unknownHostSessions == ["blocked.n1"])
        #expect(AcpmuxQuitProof.decide(blocked, chief: [], daemonExited: true) == .agentsStillRunning(["blocked.n1"]))
        #expect(exits.waited.withLock { $0 }.isEmpty, "a record with no host behind it was waited for")
    }
}
