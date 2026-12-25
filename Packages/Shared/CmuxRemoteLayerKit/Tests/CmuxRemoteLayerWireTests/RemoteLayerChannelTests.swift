import Darwin
import Dispatch
import Foundation
import os
import Testing
@testable import CmuxRemoteLayerWire

/// What a channel delivered, in order.
enum ChannelEvent: Equatable, Sendable {
    case message(RemoteLayerMessage)
    case closed(RemoteLayerChannel.CloseReason)
}

struct TimedOut: Error, CustomStringConvertible {
    let what: String
    var description: String { "timed out waiting for \(what)" }
}

/// A channel on its own private serial queue whose callbacks feed an AsyncStream the test reads with a bounded wait.
final class Endpoint: Sendable {
    let channel: RemoteLayerChannel
    let queue: DispatchQueue
    private let stream: AsyncStream<ChannelEvent>
    private let iterator: IteratorBox

    private final class IteratorBox: @unchecked Sendable {
        var iterator: AsyncStream<ChannelEvent>.Iterator
        init(_ iterator: AsyncStream<ChannelEvent>.Iterator) { self.iterator = iterator }
    }

    init(fd: Int32, label: String) {
        let queue = DispatchQueue(label: "test.\(label)")
        let (stream, continuation) = AsyncStream<ChannelEvent>.makeStream()
        self.queue = queue
        self.stream = stream
        iterator = IteratorBox(stream.makeAsyncIterator())
        channel = RemoteLayerChannel(
            fd: fd, queue: queue, label: "test.\(label).io",
            onMessage: { continuation.yield(.message($0)) },
            onClose: { continuation.yield(.closed($0)); continuation.finish() }
        )
    }

    /// The next event, or a `TimedOut` failure after `seconds`. Only one caller at a time (tests are sequential).
    func next(within seconds: Double = 10, _ what: String = "an event") async throws -> ChannelEvent {
        let box = iterator
        return try await withThrowingTaskGroup(of: ChannelEvent?.self) { group in
            group.addTask {
                var iterator = box.iterator
                let event = await iterator.next()
                box.iterator = iterator
                return event
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw TimedOut(what: what)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let event = first else { throw TimedOut(what: "\(what) (stream ended)") }
            return event
        }
    }

    func nextClose(within seconds: Double = 10) async throws -> RemoteLayerChannel.CloseReason {
        while true {
            if case .closed(let reason) = try await next(within: seconds, "a close") { return reason }
        }
    }
}

func makeSocketPair() throws -> (Int32, Int32) {
    var fds: [Int32] = [-1, -1]
    let result = socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
    try #require(result == 0, "socketpair failed: errno \(errno)")
    return (fds[0], fds[1])
}

func writeAll(_ fd: Int32, _ data: Data) {
    data.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
            let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
            if n > 0 { offset += n } else if errno != EINTR { return }
        }
    }
}

// Serialized: the backpressure test fills several MiB of socket buffers; keep the suite's I/O from overlapping.
@Suite("RemoteLayerChannel over a socketpair", .serialized, .timeLimit(.minutes(1)))
struct RemoteLayerChannelTests {
    @Test("messages sent one way arrive in order on the other, both directions")
    func inOrder() async throws {
        let (a, b) = try makeSocketPair()
        let host = Endpoint(fd: a, label: "host")
        let helper = Endpoint(fd: b, label: "helper")

        for message in everyCase { #expect(host.channel.send(message)) }
        for (index, message) in everyCase.enumerated() {
            #expect(try await helper.next("message \(index)") == .message(message))
        }

        // Many small input messages the other way keep their order.
        let acks = (0..<500).map { RemoteLayerMessage.ack(.init(seq: UInt64($0))) }
        for ack in acks { #expect(helper.channel.send(ack)) }
        for (index, ack) in acks.enumerated() {
            #expect(try await host.next("ack \(index)") == .message(ack))
        }

        host.channel.close()
        helper.channel.close()
        #expect(try await host.nextClose() == .closedHere)
        #expect(try await helper.nextClose() == .closedHere)
    }

    @Test("a message bigger than the socket buffer arrives whole")
    func bigMessage() async throws {
        let (a, b) = try makeSocketPair()
        let host = Endpoint(fd: a, label: "host")
        let helper = Endpoint(fd: b, label: "helper")
        let big = RemoteLayerMessage.title(.init(text: String(repeating: "z", count: 2 * 1024 * 1024)))
        #expect(host.channel.send(big))
        #expect(host.channel.send(.quit))
        #expect(try await helper.next("the big title") == .message(big))
        #expect(try await helper.next("quit") == .message(.quit))
        host.channel.close()
        #expect(try await helper.nextClose() == .endOfStream)
    }

    @Test("closing one end gives the other endOfStream; the closer gets closedHere once")
    func endOfStream() async throws {
        let (a, b) = try makeSocketPair()
        let host = Endpoint(fd: a, label: "host")
        let helper = Endpoint(fd: b, label: "helper")
        #expect(host.channel.send(.ping(.init(seq: 1))))
        host.channel.close()
        host.channel.close(.peerStoppedReading)  // idempotent: the first reason wins, onClose runs once
        #expect(host.channel.isClosed)
        #expect(try await helper.next("the ping") == .message(.ping(.init(seq: 1))))
        #expect(try await helper.nextClose() == .endOfStream)
        #expect(helper.channel.isClosed)
        #expect(try await host.nextClose() == .closedHere)
        // Nothing after the one close: the stream finished.
        await #expect(throws: TimedOut.self) { _ = try await host.next(within: 0.2) }
    }

    @Test("a raw peer closing its descriptor gives endOfStream")
    func rawPeerCloses() async throws {
        let (a, b) = try makeSocketPair()
        let helper = Endpoint(fd: b, label: "helper")
        writeAll(a, RemoteLayerFraming.encode(.quit))
        Darwin.close(a)
        #expect(try await helper.next("quit") == .message(.quit))
        #expect(try await helper.nextClose() == .endOfStream)
    }

    @Test("garbage bytes give protocolError", arguments: [
        "this is not json\n",
        "{\"t\":\"mouse\",\"seq\":\"nope\"}\n",
    ])
    func garbage(bytes: String) async throws {
        let (a, b) = try makeSocketPair()
        let helper = Endpoint(fd: b, label: "helper")
        writeAll(a, RemoteLayerFraming.encode(.focus(.init(focused: true))))
        writeAll(a, Data(bytes.utf8))
        #expect(try await helper.next("the focus before the garbage") == .message(.focus(.init(focused: true))))
        let reason = try await helper.nextClose()
        guard case .protocolError(let detail) = reason else {
            Issue.record("expected protocolError, got \(reason)")
            Darwin.close(a)
            return
        }
        #expect(!detail.isEmpty)
        #expect(!helper.channel.send(.quit))
        Darwin.close(a)
    }

    @Test("a line past maxLine gives protocolError")
    func overlongLine() async throws {
        let (a, b) = try makeSocketPair()
        let helper = Endpoint(fd: b, label: "helper")
        // Written from another thread: the channel reads as it arrives, so this never blocks for long.
        let writer = Thread {
            let chunk = Data(repeating: UInt8(ascii: "a"), count: 1024 * 1024)
            var on: Int32 = 1
            _ = setsockopt(a, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            for _ in 0..<(RemoteLayerFraming.maxLine / chunk.count + 2) { writeAll(a, chunk) }
            Darwin.close(a)
        }
        writer.start()
        let reason = try await helper.nextClose(within: 20)
        #expect(reason == .protocolError("a line longer than \(RemoteLayerFraming.maxLine) bytes"))
    }

    @Test("send after close returns false")
    func sendAfterClose() async throws {
        let (a, b) = try makeSocketPair()
        let host = Endpoint(fd: a, label: "host")
        let helper = Endpoint(fd: b, label: "helper")
        host.channel.close()
        #expect(!host.channel.send(.quit))
        #expect(try await host.nextClose() == .closedHere)
        #expect(try await helper.nextClose() == .endOfStream)
        #expect(!helper.channel.send(.quit))
    }

    @Test("a peer that never reads ends the channel with peerStoppedReading")
    func peerStoppedReading() async throws {
        let (a, neverRead) = try makeSocketPair()
        defer { Darwin.close(neverRead) }
        let host = Endpoint(fd: a, label: "host")
        let big = RemoteLayerMessage.title(.init(text: String(repeating: "q", count: 512 * 1024)))
        let size = RemoteLayerFraming.encode(big).count
        // The socket buffers take some; past them, more than maxPending queues here. Bound the attempts generously.
        let limit = RemoteLayerChannel.maxPending / size + 64
        var sent = 0
        while sent < limit, host.channel.send(big) { sent += 1 }
        #expect(sent < limit, "send never refused after \(sent) messages of \(size) bytes")
        #expect(sent * size > RemoteLayerChannel.maxPending)
        #expect(host.channel.isClosed)
        #expect(!host.channel.send(.quit))
        #expect(try await host.nextClose() == .peerStoppedReading)
    }

    @Test("deinit closes the descriptor: the peer sees endOfStream")
    func deinitCloses() async throws {
        let (a, b) = try makeSocketPair()
        let helper = Endpoint(fd: b, label: "helper")
        do {
            let channel = RemoteLayerChannel(fd: a, queue: DispatchQueue(label: "test.deinit"), onMessage: { _ in }, onClose: { _ in })
            #expect(channel.send(.quit))
        }
        #expect(try await helper.next("quit") == .message(.quit))
        #expect(try await helper.nextClose() == .endOfStream)
    }

    @Test("the peer's pid is the process that sent what was read, as the kernel reports it")
    func peerPID() async throws {
        let (a, b) = try makeSocketPair()
        // A child with the other end as its stdout sends one line, then stays (a closed end has no peer).
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, b, STDOUT_FILENO)
        let words: [String] = ["/bin/sh", "-c", #"printf '{"t":"ack","seq":1}\n'; exec /bin/sleep 30"#]
        let argv: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var child: pid_t = 0
        #expect(posix_spawn(&child, "/bin/sh", &actions, nil, argv, nil) == 0)
        Darwin.close(b)
        defer {
            Darwin.kill(child, SIGKILL)
            var status: Int32 = 0
            while waitpid(child, &status, 0) < 0, errno == EINTR {}
        }
        let host = Endpoint(fd: a, label: "host")
        #expect(try await host.next("the child's ack") == .message(.ack(.init(seq: 1))))
        #expect(host.channel.peerPID == child)
        #expect(host.channel.peerPID != getpid())
        host.channel.close()
        #expect(host.channel.peerPID == nil)
    }

    /// A peer writing far faster than its messages are handled (a stalled main thread, or a flood) waits on its own
    /// writes: at most `maxInFlight` messages are read ahead of handling, every message arrives in order, a slice of
    /// `deliverySlice` at a time, and the close comes once, last.
    @Test("a flood waits on its own writes: at most maxInFlight read ahead, delivered in order and in slices")
    func floodWaits() async throws {
        let (a, b) = try makeSocketPair()
        let total = 20_000
        let flood = Flood(channelFD: b)
        let written = WriteCount()
        let writer = Thread {
            for seq in 0..<total {
                writeAll(a, RemoteLayerFraming.encode(.ack(.init(seq: UInt64(seq)))))
                written.add()
            }
            Darwin.close(a)
        }
        writer.start()
        // Handling is stalled on the first message: reading stops at maxInFlight, and the writer waits.
        try await waitUntil("maxInFlight messages in flight") { flood.channel.messagesInFlight == RemoteLayerChannel.maxInFlight }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(flood.channel.messagesInFlight == RemoteLayerChannel.maxInFlight)
        #expect(written.value < total, "the writer never waited: all \(total) messages written while nothing was handled")
        flood.gate.signal()
        try await waitUntil("the close", seconds: 30) { !flood.record.closes.isEmpty }
        let record = flood.record
        #expect(record.seqs == Array(0..<total))
        #expect(record.closes == [.endOfStream])
        #expect(record.largestInFlight <= RemoteLayerChannel.maxInFlight)
        // A turn queued while the second message is handled runs before the slice after it: the queue is never handed
        // the whole burst at once.
        let turn = try #require(record.turnAfter)
        #expect(turn <= RemoteLayerChannel.deliverySlice + 1, "\(turn) messages handled before a turn queued at the second")
    }

    /// A bad line read while handling is behind closes the channel only after every message before it is delivered.
    @Test("behind on handling, the messages before a bad line still arrive, then protocolError")
    func floodThenGarbage() async throws {
        let (a, b) = try makeSocketPair()
        let total = RemoteLayerChannel.maxInFlight * 4
        let flood = Flood(channelFD: b)
        let writer = Thread {
            var stream = Data()
            for seq in 0..<total { stream.append(RemoteLayerFraming.encode(.ack(.init(seq: UInt64(seq))))) }
            stream.append(Data("this is not json\n".utf8))
            writeAll(a, stream)
            Darwin.close(a)
        }
        writer.start()
        try await waitUntil("maxInFlight messages in flight") { flood.channel.messagesInFlight == RemoteLayerChannel.maxInFlight }
        flood.gate.signal()
        try await waitUntil("the close", seconds: 30) { !flood.record.closes.isEmpty }
        let record = flood.record
        #expect(record.seqs == Array(0..<total))
        #expect(record.closes.count == 1)
        guard case .protocolError(let detail) = record.closes.first else {
            Issue.record("expected protocolError, got \(record.closes)")
            return
        }
        #expect(detail.contains("this is not json"))
    }

    /// Closing while reading waits for handling resumes the read source before cancelling it: the descriptor closes
    /// (the peer's writes fail), the messages already on their way arrive, then `closedHere` once.
    @Test("closing while reading waits releases the descriptor; messages in flight arrive, then the close")
    func closeWhileWaiting() async throws {
        let (a, b) = try makeSocketPair()
        let flood = Flood(channelFD: b)
        let writerDone = WriteCount()
        let writer = Thread {
            var on: Int32 = 1
            _ = setsockopt(a, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            // Far more than the socket's buffers hold: this write waits until the channel's end closes, then fails.
            var stream = Data()
            for seq in 0..<50_000 { stream.append(RemoteLayerFraming.encode(.ack(.init(seq: UInt64(seq))))) }
            writeAll(a, stream)
            writerDone.add()
        }
        writer.start()
        try await waitUntil("maxInFlight messages in flight") { flood.channel.messagesInFlight == RemoteLayerChannel.maxInFlight }
        flood.channel.close()
        try await waitUntil("the writer to fail on the closed descriptor") { writerDone.value == 1 }
        Darwin.close(a)
        flood.gate.signal()
        try await waitUntil("the close") { !flood.record.closes.isEmpty }
        let record = flood.record
        #expect(record.closes == [.closedHere])
        #expect(record.seqs == Array(0..<RemoteLayerChannel.maxInFlight))
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(flood.record.closes.count == 1)
    }
}

/// Polls `condition` every 10 ms until it holds, or throws ``TimedOut`` after `seconds`.
func waitUntil(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        guard Date() < deadline else { throw TimedOut(what: what) }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
}

/// A channel on a private serial queue (standing in for the main queue) whose handling stalls on the first message
/// until `gate` is signalled; it records what arrives and how many messages were in flight at each.
final class Flood: Sendable {
    struct Record: Sendable {
        var seqs: [Int] = []
        var closes: [RemoteLayerChannel.CloseReason] = []
        var largestInFlight = 0
        /// Messages handled when a turn of the queue, queued while the second message was handled, ran.
        var turnAfter: Int?
    }

    let gate: DispatchSemaphore
    let channel: RemoteLayerChannel
    private let state: OSAllocatedUnfairLock<Record>
    var record: Record { state.withLock { $0 } }

    init(channelFD fd: Int32) {
        let queue = DispatchQueue(label: "test.flood")
        let state = OSAllocatedUnfairLock(initialState: Record())
        let gate = DispatchSemaphore(value: 0)
        let held = HeldChannel()
        self.gate = gate
        self.state = state
        channel = RemoteLayerChannel(fd: fd, queue: queue, label: "test.flood.io", onMessage: { message in
            guard case .ack(let ack) = message else { return }
            let inFlight = held.channel?.messagesInFlight ?? 0
            state.withLock {
                $0.seqs.append(Int(ack.seq))
                $0.largestInFlight = max($0.largestInFlight, inFlight)
            }
            if ack.seq == 0 { gate.wait() }
            if ack.seq == 1 {
                queue.async { state.withLock { $0.turnAfter = $0.seqs.count } }
            }
        }, onClose: { reason in
            state.withLock { $0.closes.append(reason) }
        })
        held.channel = channel
    }
}

/// The channel, for its own callbacks to read (weak: the channel holds them).
final class HeldChannel: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<Void>(initialState: ())
    private weak var _channel: RemoteLayerChannel?
    var channel: RemoteLayerChannel? {
        get { lock.withLock { _ in _channel } }
        set { lock.withLock { _ in _channel = newValue } }
    }
}

final class WriteCount: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    var value: Int { count.withLock { $0 } }
    func add() { count.withLock { $0 += 1 } }
}
