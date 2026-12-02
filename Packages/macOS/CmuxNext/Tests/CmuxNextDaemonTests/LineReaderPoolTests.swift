import CmuxNextCompat
import Darwin
import Foundation
import Testing
@testable import CmuxNextDaemon

/// The app held one blocked reader thread per daemon socket: 142 of them on a busy laptop (2026-11-30). Every
/// socket now shares a few pool threads; these pin what a dedicated thread gave: lines in order per socket,
/// replies matched, EOF seen, and backpressure that stops the socket without blocking its loop mates.
@Suite(.timeLimit(.minutes(2))) struct LineReaderPoolTests {
    @Test func oneHundredFiftySocketsShareTwoThreadsAndKeepTheirLineOrder() async throws {
        let pool = LineReaderPool(loopCount: 2)
        let server = try TestListener()
        defer { server.close() }
        let sockets = 150, ticks = 20
        let seen = Mutex([Int: [Int]]())
        var transports: [LineTransport] = []
        var peers: [Int32] = []
        for index in 0..<sockets {
            let transport = try LineTransport(path: server.path, readerPool: pool)
            peers.append(try server.accept())
            transport.start(onEvent: { name, line, _ in
                guard name == "tick", let n = TestListener.number(line, "n") else { return }
                seen.withLock { $0[index, default: []].append(n) }
            }, onClose: { _ in })
            transports.append(transport)
        }
        for peer in peers {
            for n in 1...ticks { TestListener.write(peer, #"{"event":"tick","n":\#(n)}"#) }
        }
        #expect(await waitUntil { seen.withLock { $0.values.reduce(0) { $0 + $1.count } } == sockets * ticks })
        let orders = seen.withLock { $0 }
        #expect(orders.count == sockets)
        #expect(orders.values.allSatisfy { $0 == Array(1...ticks) })
        #expect(pool.threadCount == 2)
        #expect(pool.socketCounts.reduce(0, +) == sockets)
        #expect((pool.socketCounts.max() ?? 0) - (pool.socketCounts.min() ?? 0) <= 1)
        // The perf doctor's counters saw every tick's bytes.
        let counters = pool.counters
        #expect(counters.reads >= 1)
        #expect(counters.bytes >= UInt64(sockets * ticks * #"{"event":"tick","n":1}"#.utf8.count))

        // A request on one socket gets its reply while the others stay quiet.
        let peer = peers[7]
        let answer = Task.detached {
            let request = TestListener.readLine(peer)
            let id = TestListener.number(Data(request.utf8), "id") ?? 0
            TestListener.write(peer, #"{"id":\#(id),"ok":true,"data":{"pong":1}}"#)
        }
        let response = try await transports[7].request(cmd: "ping", timeout: .seconds(5)) { id in
            Data(#"{"id":\#(id),"cmd":"ping"}"#.utf8)
        }
        await answer.value
        #expect(String(decoding: response.line, as: UTF8.self).contains(#""pong":1"#))

        for transport in transports { transport.close() }
        #expect(await waitUntil { pool.socketCounts.reduce(0, +) == 0 })
        for peer in peers { Darwin.close(peer) }
    }

    @Test func aPausedSocketReadsNothingUntilItResumes() async throws {
        let pool = LineReaderPool(loopCount: 1)
        let server = try TestListener()
        defer { server.close() }
        let transport = try LineTransport(path: server.path, readerPool: pool)
        let peer = try server.accept()
        defer { Darwin.close(peer) }
        let seen = Mutex([Int]())
        transport.start(onEvent: { _, line, _ in
            guard let n = TestListener.number(line, "n") else { return }
            seen.withLock { $0.append(n) }
            if n == 1 { transport.pauseReading() }
        }, onClose: { _ in })
        TestListener.write(peer, #"{"event":"tick","n":1}"#)
        #expect(await waitUntil { seen.withLock { $0 } == [1] })
        TestListener.write(peer, #"{"event":"tick","n":2}"#)
        TestListener.write(peer, #"{"event":"tick","n":3}"#)
        try await Task.sleep(for: .milliseconds(300))
        #expect(seen.withLock { $0 } == [1], "a paused socket was read")
        transport.resumeReading()
        #expect(await waitUntil { seen.withLock { $0 } == [1, 2, 3] })
        transport.close()
    }

    @Test func closingAPausedTransportStillEndsIt() async throws {
        let pool = LineReaderPool(loopCount: 1)
        let server = try TestListener()
        defer { server.close() }
        let transport = try LineTransport(path: server.path, readerPool: pool)
        let peer = try server.accept()
        defer { Darwin.close(peer) }
        let closed = Mutex<TransportCloseReason?>(nil)
        transport.start(onEvent: { _, _, _ in transport.pauseReading() }, onClose: { reason in closed.withLock { $0 = reason } })
        TestListener.write(peer, #"{"event":"tick","n":1}"#)
        #expect(await waitUntil { transport.isReaderPausedForTests })
        transport.close()
        #expect(await waitUntil { closed.withLock { $0 } == .closedByClient })
        #expect(await waitUntil { pool.socketCounts == [0] })
    }

    @Test func thePeerClosingEndsTheTransportWithEOF() async throws {
        let pool = LineReaderPool(loopCount: 1)
        let server = try TestListener()
        defer { server.close() }
        let transport = try LineTransport(path: server.path, readerPool: pool)
        let peer = try server.accept()
        let closed = Mutex<TransportCloseReason?>(nil)
        transport.start(onEvent: { _, _, _ in }, onClose: { reason in closed.withLock { $0 = reason } })
        Darwin.close(peer)
        #expect(await waitUntil { closed.withLock { $0 } == .lost("EOF") })
        #expect(!transport.peerProcessIsAlive)
    }

    @Test func aGatedTerminalQueuePausesItsReaderInsteadOfBlocking() async {
        let queue = TerminalEventQueue(highWater: 100, lowWater: 50)
        let calls = Mutex([String]())
        queue.attachReader(pause: { calls.withLock { $0.append("pause") } }, resume: { calls.withLock { $0.append("resume") } })
        queue.arm()
        queue.push(.output(Data(count: 80), colors: nil))
        #expect(calls.withLock { $0 }.isEmpty)
        // Past the high water mark: the push returns (a blocking push would hang this test) and the reader pauses once.
        queue.push(.output(Data(count: 80), colors: nil))
        queue.push(.output(Data(count: 80), colors: nil))
        #expect(calls.withLock { $0 } == ["pause"])
        #expect(queue.isReaderPaused)
        // Drained below the low water mark: the reader resumes.
        _ = await queue.next()
        #expect(calls.withLock { $0 } == ["pause", "resume"])
        queue.push(.output(Data(count: 200), colors: nil))
        #expect(calls.withLock { $0 } == ["pause", "resume", "pause"])
        // Finishing releases a paused reader, so it reads the EOF.
        queue.finish()
        #expect(calls.withLock { $0 } == ["pause", "resume", "pause", "resume"])
    }

    private func waitUntil(_ condition: @Sendable () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}

/// A Unix socket the tests' transports connect to; each accepted descriptor is the daemon's end.
private final class TestListener: Sendable {
    let path: String
    private let fd: Int32

    init() throws {
        path = "/tmp/cmux-pool-\(UUID().uuidString.prefix(8)).sock"
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            let bytes = Array(path.utf8)
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 256) == 0 else { throw POSIXError(.EADDRINUSE) }
    }

    func accept() throws -> Int32 {
        let client = Darwin.accept(fd, nil, nil)
        guard client >= 0 else { throw POSIXError(.ECONNABORTED) }
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return client
    }

    func close() {
        Darwin.close(fd)
        unlink(path)
    }

    static func write(_ fd: Int32, _ line: String) {
        let bytes = Array((line + "\n").utf8)
        var sent = 0
        while sent < bytes.count {
            let count = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + sent, bytes.count - sent) }
            guard count > 0 else { return }
            sent += count
        }
    }

    static func readLine(_ fd: Int32) -> String {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while Darwin.read(fd, &byte, 1) == 1, byte != 0x0A { bytes.append(byte) }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func number(_ line: Data, _ key: String) -> Int? {
        ((try? JSONSerialization.jsonObject(with: line)) as? [String: Any])?[key] as? Int
    }
}
