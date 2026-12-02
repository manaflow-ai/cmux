@testable import CmuxNextControl
import CmuxNextCompat
import Darwin
import Foundation
import Testing

/// cmux NIGHTLY, 2026-12-02: every `cmux` app command answered app.unreachable for hours while the app ran. The socket
/// file was the app's own (unchanged since launch), but its listener had stopped accepting, so 64 of 64 connections
/// waited in its backlog, and macOS refuses a connect to a full Unix-socket backlog with ECONNREFUSED: the answer a
/// dead socket gives. So a second server's stale check (probe, then unlink) would take the live app's path, and a
/// socket file put over the path stayed there, since the path watch only acted on a missing file.
@Suite(.serialized, .timeLimit(.minutes(1))) struct ControlSocketOwnershipTests {
    func makeServer(path: String, accept: @escaping ControlSocketServer.AcceptCall = { Darwin.accept($0, nil, nil) }) throws -> ControlSocketServer {
        let router = ControlRouter(identity: testIdentity(), executor: RecordingExecutor(), configuration: .loadTolerant)
        router.updateCatalog(sampleCatalog())
        let server = ControlSocketServer(configuration: .init(path: path, accessMode: .automation), router: router, accept: accept)
        try server.start()
        return server
    }

    func address(_ path: String) -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        return address
    }

    /// Nonblocking connects to `path` until the kernel refuses one; the open clients hold the backlog full.
    func fillBacklog(_ path: String) -> (clients: [Int32], refused: Bool) {
        var clients: [Int32] = []
        var target = address(path)
        for _ in 0..<512 {
            let client = socket(AF_UNIX, SOCK_STREAM, 0)
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK)
            let result = withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            let code = errno
            guard result == 0 else {
                close(client)
                return (clients, code == ECONNREFUSED)
            }
            clients.append(client)
        }
        return (clients, false)
    }

    /// A socket file at `path` that nothing listens on (a crashed server's leftover).
    func deadSocket(at path: String) throws {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        var target = address(path)
        let bound = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(bound == 0)
    }

    func inode(_ path: String) -> ino_t? {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_ino : nil
    }

    /// Pings until a connect answers or `limit` passes.
    func pingWithin(_ path: String, _ limit: Duration) async -> String? {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if let client = try? LineClient(path: path) { return client.send("ping") }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    /// A second app of the same build (a second launch, an update's relaunch racing the old one) found the live app's
    /// socket refusing (its backlog full) and took it as a crashed run's leftover: unlink, bind. The live app then
    /// listened on a file nobody could reach until it quit.
    @Test func aSecondServerNeverTakesTheSocketOfAServerThatStoppedAccepting() async throws {
        let path = temporarySocketPath()
        let stalled = Atomic<Bool>(true)
        let first = try makeServer(path: path) { descriptor in
            guard !stalled.load(ordering: .relaxed) else {
                errno = EMFILE  // accept fails while the connection stays queued: the listener backs off
                return -1
            }
            return Darwin.accept(descriptor, nil, nil)
        }
        defer { first.stop() }
        let original = try #require(inode(path))
        let (clients, refused) = fillBacklog(path)
        defer { clients.forEach { close($0) } }
        try #require(refused, "the kernel refused no connect after \(clients.count) waiting ones")
        try #require(ControlSocketServer.probe(path) == .refused, "a full backlog looks like a dead socket")

        #expect(throws: ControlSocketServer.StartError.addressInUse(path)) {
            let second = try makeServer(path: path)
            second.stop()
        }
        #expect(inode(path) == original, "the second server replaced the first server's socket file")

        // The first server accepts again: its socket is still reachable at the path.
        stalled.store(false, ordering: .relaxed)
        #expect(await pingWithin(path, .seconds(10)) == "PONG")
    }

    /// Something put another socket file over the path (a rename onto it, or an unlink and a bind). The old watch
    /// acted only on a missing file, so the server kept listening on a file no longer at its path, and every connect
    /// met the dead socket. The server takes its path back from a socket nothing listens on.
    @Test func aDeadSocketPutOverThePathIsReplacedByTheServers() async throws {
        let path = temporarySocketPath()
        let server = try makeServer(path: path)
        defer { server.stop() }
        #expect(try LineClient(path: path).send("ping") == "PONG")

        let other = temporarySocketPath()
        try deadSocket(at: other)
        let dead = try #require(inode(other))
        #expect(rename(other, path) == 0)

        #expect(await pingWithin(path, .seconds(5)) == "PONG", "a new connect reaches the server again")
        #expect(inode(path) != dead, "the dead socket still holds the path")
        var info = stat()
        #expect(lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK && info.st_mode & 0o777 == 0o600)
        server.stop()
        #expect(access(path, F_OK) != 0, "stop removes the socket the server put back")
    }

    /// The NIGHTLY's listener stopped accepting while the app ran: its read source no longer fired, nothing woke the
    /// accept handler, and the backlog filled. The health check sees connections wait with no accept and puts a new
    /// read source on the same socket; the socket file and its path stay.
    @Test func aListenerWhoseSourceStopsFiringAcceptsAgain() async throws {
        let path = temporarySocketPath()
        let router = ControlRouter(identity: testIdentity(), executor: RecordingExecutor(), configuration: .loadTolerant)
        let server = ControlSocketServer(configuration: .init(path: path, accessMode: .automation), router: router,
                                         accept: { Darwin.accept($0, nil, nil) },
                                         healthInterval: .milliseconds(200), stallConfirmation: .milliseconds(200))
        try server.start()
        defer { server.stop() }
        #expect(try LineClient(path: path).send("ping") == "PONG")
        let original = try #require(inode(path))

        server.silenceAcceptSourceForTesting()
        let client = try LineClient(path: path)  // queued in the backlog; nothing accepts it until the check does
        #expect(client.send("ping") == "PONG")
        #expect(try LineClient(path: path).send("ping") == "PONG", "a later connect is accepted by the new source")
        #expect(inode(path) == original, "the socket file stays the server's own")
    }

    /// A listener paused on an accept failure whose retry never came stayed paused for good.
    @Test func aListenerPausedWithItsRetryLostAcceptsAgain() async throws {
        let path = temporarySocketPath()
        let router = ControlRouter(identity: testIdentity(), executor: RecordingExecutor(), configuration: .loadTolerant)
        let server = ControlSocketServer(configuration: .init(path: path, accessMode: .automation), router: router,
                                         accept: { Darwin.accept($0, nil, nil) },
                                         healthInterval: .milliseconds(200), stallConfirmation: .milliseconds(200))
        try server.start()
        defer { server.stop() }
        server.pauseAcceptingWithoutRetryForTesting()
        #expect(try LineClient(path: path).send("ping") == "PONG")
    }
}
