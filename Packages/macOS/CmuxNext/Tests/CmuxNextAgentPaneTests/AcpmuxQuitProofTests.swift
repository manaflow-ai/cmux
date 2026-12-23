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
            close(try bindSocket())
        }

        /// The caller owns the descriptor and chooses whether to listen or close.
        func bindSocket() throws -> Int32 {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw Self.lastError() }
            var bound = false
            defer { if !bound { close(fd) } }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let path = Array(socket.utf8CString)
            guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
            withUnsafeMutableBytes(of: &address.sun_path) { buffer in
                path.withUnsafeBytes { buffer.copyMemory(from: $0) }
            }
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0 else { throw Self.lastError() }
            bound = true
            return fd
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

        private static func lastError() -> POSIXError {
            POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    @Test func chiefSkipsStatusOnlyForItsOwnKeeperWithAFreeDaemonLock() throws {
        let home = try Home()
        defer { home.remove() }
        let handoff = AcpmuxChiefHandoff(environment: home.environment, chiefMuxHome: home.url.path)
        #expect(!handoff.hasOnlyListenerKeeper)

        try home.leaveStaleSocket()
        try FileManager.default.moveItem(atPath: home.socket, toPath: home.url.appendingPathComponent("listeners-held.sock").path)
        #expect(handoff.hasOnlyListenerKeeper)

        var other = home.environment
        other.socketPath = home.url.appendingPathComponent("custom.sock").path
        let redirected = AcpmuxChiefHandoff(environment: other, chiefMuxHome: home.url.path)
        #expect(!redirected.hasOnlyListenerKeeper)

        let fd = try home.holdDaemonLock()
        #expect(!handoff.hasOnlyListenerKeeper)
        close(fd)
        #expect(handoff.hasOnlyListenerKeeper)
    }

    @Test func neitherChiefHandoffQueuesAStatusRequestBehindTheKeeper() async throws {
        let home = try Home()
        defer { home.remove() }
        try Data().write(to: home.url.appendingPathComponent("listeners-held.sock"))
        let fd = try home.bindSocket()
        defer { close(fd) }
        try #require(listen(fd, 4) == 0)
        try #require(fcntl(fd, F_SETFL, O_NONBLOCK) == 0)
        let handoff = AcpmuxChiefHandoff(environment: home.environment, chiefMuxHome: home.url.path)
        let stopped = try await handoff.handOffIfStale(waitFor: { false }, deferLogin: { nil })
        #expect(stopped == .proceed)
        #expect(await handoff.handOffReplaced(waitFor: { false }) == .keep)

        let client = accept(fd, nil, nil)
        let error = errno
        if client >= 0 { close(client) }
        #expect(client == -1)
        #expect(error == EWOULDBLOCK)
    }

    @Test func chiefDoesNotAssumeAnUnreadableLockIsFree() throws {
        let home = try Home()
        defer { home.remove() }
        let handoff = AcpmuxChiefHandoff(environment: home.environment, chiefMuxHome: home.url.path)
        try Data().write(to: home.url.appendingPathComponent("listeners-held.sock"))
        try FileManager.default.createDirectory(at: home.url.appendingPathComponent("daemon.lock"), withIntermediateDirectories: false)
        #expect(!handoff.hasOnlyListenerKeeper)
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
}
