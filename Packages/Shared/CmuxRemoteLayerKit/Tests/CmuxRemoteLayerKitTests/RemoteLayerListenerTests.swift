import Darwin
import Dispatch
import Foundation
import os
import Testing
@testable import CmuxRemoteLayerKit

/// A listening helper's socket (``RemoteLayerListener``): one connection at a time, from this user, and given an
/// admission (``RemoteLayerHelper/start(listen:admitting:)``) only from a process it admits, asked off the main thread.
/// An embedded cmux takes only its own code this way; it once took any process of the person's. The listener is the
/// socket alone: these need no window server.
@MainActor @Suite(.serialized)
struct RemoteLayerListenerTests {
    /// Without an admission (any helper of the SDK, as before), a process of this user is taken as it connects.
    @Test func withoutAnAdmissionItTakesThisUsersPeer() async throws {
        let socket = try ListeningSocket()
        defer { socket.close() }
        let taken = Taken()
        defer { taken.close() }
        let listener = RemoteLayerListener(fd: socket.fd, admits: nil, idle: { taken.open == nil }, accepted: taken.take)
        let client = try socket.connect()
        defer { Darwin.close(client) }
        try await Self.until { taken.all.count == 1 }
        withExtendedLifetime(listener) {}
    }

    /// A connection the admission refuses is closed and never reaches the helper. While it is asked about, no other
    /// connection is taken; the next waits, and is asked about in turn. The admission runs off the main thread, with the
    /// audit token of the process that connected.
    @Test func aRefusedConnectionIsClosedAndTheNextIsAskedInTurn() async throws {
        let socket = try ListeningSocket()
        defer { socket.close() }
        let taken = Taken()
        defer { taken.close() }
        let asked = OSAllocatedUnfairLock(initialState: [(pid: UInt32, onMain: Bool)]())
        let firstAnswer = DispatchSemaphore(value: 0)
        let listener = RemoteLayerListener(fd: socket.fd, admits: { token in
            let count = asked.withLock { list in
                list.append((token.val.5, Thread.isMainThread))
                return list.count
            }
            guard count == 1 else { return true }
            firstAnswer.wait()
            return false
        }, idle: { taken.open == nil }, accepted: taken.take)

        let refused = try socket.connect()
        defer { Darwin.close(refused) }
        try await Self.until { asked.withLock { $0.count } == 1 }
        let next = try socket.connect()
        defer { Darwin.close(next) }
        try await Task.sleep(for: .milliseconds(200)) // test: the second connection waits while the first is asked about
        #expect(asked.withLock { $0.count } == 1)
        #expect(taken.all.isEmpty)

        firstAnswer.signal()
        try await Self.until { taken.all.count == 1 }
        #expect(Self.closedByPeer(refused))
        let answers = asked.withLock { $0 }
        #expect(answers.count == 2)
        #expect(answers.allSatisfy { $0.pid == UInt32(getpid()) && !$0.onMain })
        withExtendedLifetime(listener) {}
    }

    /// While the helper has a connection, the socket is not watched: a second connection waiting there kept the socket
    /// readable, and its source fired again and again on the main thread until the first closed. It is taken once the
    /// first closes.
    @Test func itWatchesTheSocketOnlyWhileItCanTakeAConnection() async throws {
        let socket = try ListeningSocket()
        defer { socket.close() }
        let taken = Taken()
        defer { taken.close() }
        let listener = RemoteLayerListener(fd: socket.fd, admits: nil, idle: {
            taken.idleAsked += 1
            return taken.open == nil
        }, accepted: taken.take)
        let first = try socket.connect()
        defer { Darwin.close(first) }
        try await Self.until { taken.all.count == 1 }
        taken.idleAsked = 0
        let second = try socket.connect()
        defer { Darwin.close(second) }
        try await Task.sleep(for: .milliseconds(300)) // test: a spinning source would ask thousands of times meanwhile
        #expect(taken.idleAsked == 0)
        #expect(taken.all.count == 1)

        taken.open = nil
        listener.acceptNext()
        try await Self.until { taken.all.count == 2 }
    }

    /// The helpers' connections, as the listener hands them over.
    @MainActor final class Taken {
        var all: [Int32] = []
        /// The connection the helper has open.
        var open: Int32?
        /// How often the listener asked whether the helper takes a connection.
        var idleAsked = 0

        func take(_ fd: Int32) {
            all.append(fd)
            open = fd
        }

        func close() {
            for fd in all { Darwin.close(fd) }
        }
    }

    /// A listening Unix socket, as the helper makes one: non-blocking.
    struct ListeningSocket {
        let fd: Int32
        let path: String

        init() throws {
            let path = "/tmp/rlp-listen-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
            self.path = path
            fd = try Self.socket(bound: path) { fd, address, size in
                guard Darwin.bind(fd, address, size) == 0, Darwin.listen(fd, 4) == 0 else { return false }
                return fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0
            }
        }

        /// A connection to it from this process.
        func connect() throws -> Int32 {
            try Self.connect(to: path)
        }

        /// A connection from this process to the socket at `path`.
        static func connect(to path: String) throws -> Int32 {
            try socket(bound: path) { fd, address, size in Darwin.connect(fd, address, size) == 0 }
        }

        func close() {
            Darwin.close(fd)
            unlink(path)
        }

        private static func socket(bound path: String, _ use: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Bool) throws -> Int32 {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { raw in
                raw.copyBytes(from: Array(path.utf8))
                raw[path.utf8.count] = 0
            }
            let done = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { use(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard fd >= 0, done else {
                if fd >= 0 { Darwin.close(fd) }
                throw POSIXError(.EADDRNOTAVAIL)
            }
            return fd
        }
    }

    /// Whether the other end of `fd` closed it: a read finds the end within a few seconds.
    static func closedByPeer(_ fd: Int32) -> Bool {
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var byte: UInt8 = 0
        return Darwin.read(fd, &byte, 1) == 0
    }

    /// What a read of `fd` returns once it can be read, without blocking the main thread (a helper there writes to it):
    /// 0 when the other end closed it.
    static func readWhenReady(_ fd: Int32) async throws -> Int {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        try await until {
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            return poll(&ready, 1, 0) == 1
        }
        var bytes = [UInt8](repeating: 0, count: 256)
        return Darwin.read(fd, &bytes, bytes.count)
    }

    static func until(_ condition: @MainActor () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("timed out", sourceLocation: sourceLocation)
                return
            }
            try await Task.sleep(for: .milliseconds(10)) // test: polls a condition, with a deadline
        }
    }
}
