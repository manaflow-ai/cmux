import CmuxNextAgentActivity
import CmuxNextBridge
import CmuxNextDaemon
@testable import CmuxNextAgentLanes
import CmuxNextWakeups
import Darwin
import Foundation
import Testing

@MainActor @Suite struct TurnStateFeedStaleSocketTests {
    private static func makeTempDir() throws -> URL {
        // Short path under /tmp so sockaddr_un.sun_path (104 bytes) never overflows.
        let dir = URL(fileURLWithPath: "/tmp/cmux-stale-sock-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func bindUnixSocket(at path: String, listen backlog: Int32? = nil) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        try #require(utf8.count < MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { buf in
            buf.copyBytes(from: utf8)
            buf[utf8.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        if let backlog {
            guard Darwin.listen(fd, backlog) == 0 else {
                let err = errno
                Darwin.close(fd)
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }
        }
        return fd
    }

    private static func waitUntil(_ condition: @MainActor () -> Bool, timeout: Duration = .seconds(5)) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    @Test func connectErrorReportsEconnrefusedOnStaleSocket() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sock = dir.appendingPathComponent("stale.sock").path
        let fd = try Self.bindUnixSocket(at: sock)
        Darwin.close(fd) // leave stale socket inode behind

        let closed = AsyncStream<Void>.makeStream()
        let connection = AgentActivityLineConnection(path: sock)
        connection.start(send: Data(), onLine: { _ in }, onClose: { closed.continuation.yield() })
        for await _ in closed.stream { break }
        #expect(connection.connectError == ECONNREFUSED)
    }

    @Test func staleSocketParksOnDirectoryWatchAndWakesOnReplacement() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sock = dir.appendingPathComponent("acpmux.sock").path

        // 1. Create a stale Unix socket (bound and closed without unlink).
        let staleFD = try Self.bindUnixSocket(at: sock)
        Darwin.close(staleFD)

        let turns = AgentTurnStateStore()
        let lanes = AgentLaneStore()
        let feed = AgentTurnStateFeed(socketPath: sock, turns: turns, lanes: lanes, mirroring: "chief:test")
        feed.backoff = Backoff(initial: .milliseconds(10), maximum: .milliseconds(20), jitter: 0)
        feed.maxRefusedAttempts = 3
        feed.start(localHost: nil)

        // 2. After 3 ECONNREFUSED attempts, the feed parks on the directory watch with no reconnect timer.
        try await Self.waitUntil { feed.parkedStaleSocket != nil }
        #expect(feed.reconnect == nil, "parked stale socket must not schedule a 30 s reconnect timer")
        #expect(feed.directoryWatch != nil, "parked stale socket must hold a directory watch")
        #expect(feed.connectAttempts == 3)

        // 3. Unrelated writes in the same directory must not wake or reconnect against the same stale inode.
        try Data("beat".utf8).write(to: dir.appendingPathComponent("daemon.beat"))
        try await Task.sleep(for: .milliseconds(80))
        #expect(feed.parkedStaleSocket != nil)
        #expect(feed.connectAttempts == 3, "unrelated directory writes must not re-attempt a parked stale socket")

        // 4. Replacing the stale socket with a live listener wakes the directory watch and connects.
        Darwin.unlink(sock)
        let serverFD = try Self.bindUnixSocket(at: sock, listen: 4)
        let accepted = Task.detached { () -> Bool in
            var client = Darwin.accept(serverFD, nil, nil)
            while client < 0, errno == EINTR { client = Darwin.accept(serverFD, nil, nil) }
            guard client >= 0 else { return false }
            defer { Darwin.close(client) }
            // Drain the watch request and send one valid watch page reply.
            var buf = [UInt8](repeating: 0, count: 4096)
            _ = Darwin.recv(client, &buf, buf.count, 0)
            let reply = #"{"jsonrpc":"2.0","id":2,"result":{"sessions":[{"sessionId":"s1","indicator":"working","updatedAt":1}]}}"# + "\n"
            _ = reply.withCString { Darwin.send(client, $0, strlen($0), 0) }
            // Keep open briefly so the client applies the page before close.
            try? await Task.sleep(for: .milliseconds(200))
            return true
        }
        defer { Darwin.close(serverFD) }

        let ref = AgentSessionRef(host: "chief:test", session: "s1")
        try await Self.waitUntil { feed.parkedStaleSocket == nil && turns.state(for: ref) == .working }
        #expect(await accepted.value)
        #expect(turns.state(for: ref) == .working)
    }
}
