import Darwin
import Dispatch
import Foundation
import os

/// One end of the protocol's socket (a `socketpair` end, or a connected Unix socket): reads with a dispatch source,
/// writes without blocking. Event-driven both ways: no thread waits in `read`, no timer polls.
///
/// Bounded both ways. Bytes the peer has not read yet queue here up to ``maxPending``; past that the peer has stopped
/// reading (hung, or stuck in a loop) and the channel closes with ``CloseReason/peerStoppedReading``. Messages read and
/// not yet handled are at most ``maxInFlight``: past that the channel stops reading until `queue` catches up, so a peer
/// writing faster than its messages are handled waits on its own writes (the socket's buffer fills) instead of piling
/// work and memory onto `queue`. A line past ``RemoteLayerFraming/maxLine`` or a line that is no message closes it with
/// ``CloseReason/protocolError(_:)``. `onMessage` and `onClose` run on `queue`, at most ``deliverySlice`` messages a
/// turn of it; `onClose` runs once, after every message delivered before it.
// crash-allow: mutable state is the lock's `State`; `framing`, `backlog`, `waitingClose` are touched on `ioQueue` only
public final class RemoteLayerChannel: @unchecked Sendable {
    /// 4 MiB of unread messages: thousands of input events, or a large drop.
    public static let maxPending = 4 * 1024 * 1024
    /// Messages read and handed to `queue` but not handled yet. A peer sends a few messages per input event and per
    /// display refresh (an ack, a cursor, a frame), so 256 is a second or more of a busy peer's traffic: `queue` (the
    /// main thread, on both sides of a pane) is that far behind only when it is stalled or the peer floods it, and then
    /// the peer's writes wait. Most messages are under 1 KiB, so this holds about 256 KiB; the large ones (pictures,
    /// accessibility trees, drops) answer requests or are paced by the SDK.
    public static let maxInFlight = 256
    /// Messages delivered in one turn of `queue`. The rest go in a later turn, so input events and drawing on a main
    /// queue run between slices of a long burst instead of after all of it.
    public static let deliverySlice = 64
    /// Reading starts again once handling brings the messages in flight down to this.
    static let resumeAt = maxInFlight / 2

    public enum CloseReason: Equatable, Sendable {
        /// The peer closed its end (it ended or quit).
        case endOfStream
        case peerStoppedReading
        case protocolError(String)
        case closedHere
        case ioError(Int32)
    }

    private struct State {
        var fd: Int32
        var pending = Data()
        var writeSourceRunning = false
        /// Closes once `pending` is written (``RemoteLayerChannel/closeWhenSent()``).
        var closesWhenSent = false
        /// The read source is suspended: `queue` is ``maxInFlight`` behind, or a close waits for the backlog.
        var readSuspended = false
        var closed = false
    }

    private let state: OSAllocatedUnfairLock<State>
    private let ioQueue: DispatchQueue
    private let readSource: any DispatchSourceRead
    private let writeSource: any DispatchSourceWrite
    private var framing = RemoteLayerFraming()  // touched on ioQueue only
    /// Messages read and not yet handed to `outbox` (it had no room): at most one read's worth. On ioQueue only.
    private var backlog: [RemoteLayerMessage] = []
    /// The end of the stream, or a protocol or I/O error, read while `backlog` still held messages: the close waits
    /// for them, so what arrives never depends on when `queue` caught up. On ioQueue only.
    private var waitingClose: CloseReason?
    /// The messages and the close on their way to `queue`. Its own object: a close from `deinit` still reaches `queue`.
    private let outbox: RemoteLayerChannelOutbox
    private let peek: (@Sendable (RemoteLayerMessage) -> Void)?

    /// Takes ownership of `fd` and starts reading. `queue` gets the messages and the close. `peek` sees each message
    /// as soon as it is read, on the channel's own queue, before `queue` gets it: for a reader that waits on `queue`'s
    /// thread for a reply (a pane holding a resize for its helper). While `queue` is ``maxInFlight`` behind, nothing
    /// is read, so `peek` too sees a message only once `queue` catches up.
    public init(fd: Int32, queue: DispatchQueue, label: String = "cmux.remote-layer.channel",
                peek: (@Sendable (RemoteLayerMessage) -> Void)? = nil,
                onMessage: @escaping @Sendable (RemoteLayerMessage) -> Void,
                onClose: @escaping @Sendable (CloseReason) -> Void) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        state = OSAllocatedUnfairLock(initialState: State(fd: fd))
        ioQueue = DispatchQueue(label: label)
        outbox = RemoteLayerChannelOutbox(queue: queue, onMessage: onMessage, onClose: onClose)
        self.peek = peek
        readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        writeSource = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: ioQueue)
        readSource.setEventHandler { [weak self] in self?.readAvailable() }
        writeSource.setEventHandler { [weak self] in self?.flush() }
        // The descriptor closes once both sources are cancelled: never while a handler may still use it.
        let group = DispatchGroup()
        group.enter()
        group.enter()
        readSource.setCancelHandler { group.leave() }
        writeSource.setCancelHandler { group.leave() }
        group.notify(queue: ioQueue) { Darwin.close(fd) }
        outbox.whenDrained { [weak self] inFlight in
            if inFlight <= Self.resumeAt { self?.resumeReading() }
        }
        readSource.activate()
    }

    deinit {
        close(.closedHere)
    }

    /// Sends one message; false when the channel is closed (or closed now because the peer stopped reading).
    @discardableResult
    public func send(_ message: RemoteLayerMessage) -> Bool {
        let bytes = RemoteLayerFraming.encode(message)
        enum Outcome { case sent, closed, overflow }
        let outcome: Outcome = state.withLock { state in
            guard !state.closed else { return .closed }
            if state.pending.isEmpty {
                let written = bytes.withUnsafeBytes { Darwin.write(state.fd, $0.baseAddress, $0.count) }
                if written == bytes.count { return .sent }
                state.pending.append(written > 0 ? bytes.dropFirst(written) : bytes)
            } else {
                state.pending.append(bytes)
            }
            if state.pending.count > Self.maxPending { return .overflow }
            if !state.writeSourceRunning {
                state.writeSourceRunning = true
                writeSource.resume()
            }
            return .sent
        }
        switch outcome {
        case .sent: return true
        case .closed: return false
        case .overflow:
            close(.peerStoppedReading)
            return false
        }
    }

    /// Closes the channel: the peer reads end of stream. Idempotent; `onClose` runs once, with the first reason, after
    /// every message already on its way to `queue`. Messages read but not yet on their way (``maxInFlight``) are dropped.
    public func close(_ reason: CloseReason = .closedHere) {
        let first: Bool = state.withLock { state in
            guard !state.closed else { return false }
            state.closed = true
            // A suspended source must be resumed before it can be cancelled.
            if !state.writeSourceRunning { writeSource.resume() }
            state.writeSourceRunning = true
            if state.readSuspended { readSource.resume() }
            state.readSuspended = false
            return true
        }
        guard first else { return }
        readSource.cancel()
        writeSource.cancel()
        outbox.close(reason)
    }

    /// Closes the channel once the peer took every byte already sent: a helper that ends says its last words first. A
    /// peer that reads nothing keeps it open; cmux ends such a helper after its grace.
    public func closeWhenSent() {
        let sent = state.withLock { state in
            state.closesWhenSent = true
            return state.pending.isEmpty
        }
        if sent { close() }
    }

    public var isClosed: Bool { state.withLock { $0.closed } }

    /// Messages read and handed to `queue` but not handled yet: at most ``maxInFlight``.
    var messagesInFlight: Int { outbox.inFlight }

    /// The pid of the process on the other end, as the kernel reports it (`LOCAL_PEERPID`: the last process that used
    /// that end, so the one that sent what was read); nil once closed, or when the kernel cannot say. What a peer says
    /// its pid is (`ready.pid`) is its own word; this is not.
    public var peerPID: pid_t? {
        state.withLock { state in
            guard !state.closed else { return nil }
            var pid: pid_t = 0
            var length = socklen_t(MemoryLayout<pid_t>.size)
            return getsockopt(state.fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 && pid > 0 ? pid : nil
        }
    }

    private func flush() {
        let failed: CloseReason? = state.withLock { state in
            guard !state.closed else { return nil }
            while !state.pending.isEmpty {
                let written = state.pending.withUnsafeBytes { Darwin.write(state.fd, $0.baseAddress, $0.count) }
                if written > 0 {
                    state.pending.removeFirst(written)
                } else if written < 0, errno == EAGAIN || errno == EINTR {
                    return nil
                } else {
                    return .ioError(errno)
                }
            }
            state.writeSourceRunning = false
            writeSource.suspend()
            return state.closesWhenSent ? .closedHere : nil
        }
        if let failed { close(failed) }
    }

    private func readAvailable() {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            // What was read before goes first; nothing more is read while `queue` is too far behind, or once a close
            // waits for the backlog.
            guard handBacklog() else { return }
            let fd = state.withLock { $0.closed ? -1 : $0.fd }
            guard fd >= 0 else { return }
            let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                let before = backlog.count
                do {
                    try framing.feed(Data(chunk[0..<count]), into: &backlog)
                } catch {
                    // The messages before a bad line are delivered, then the close: what arrives never depends on how
                    // the bytes were split into reads.
                    waitingClose = .protocolError(error == .lineTooLong ? "a line longer than \(RemoteLayerFraming.maxLine) bytes" : "\(error)")
                }
                if let peek { backlog[before...].forEach(peek) }
                continue
            }
            if count == 0 {
                waitingClose = .endOfStream
                continue
            }
            if errno == EAGAIN { return }
            if errno == EINTR { continue }
            waitingClose = .ioError(errno)
        }
    }

    /// Hands what `backlog` holds to `outbox`, as much as fits under ``maxInFlight``, and closes once a waiting close
    /// has nothing before it. True when reading may go on: the backlog is empty and `queue` has room. Otherwise the
    /// read source is suspended until the outbox drains to ``resumeAt``. On ioQueue.
    private func handBacklog() -> Bool {
        if !backlog.isEmpty {
            backlog.removeFirst(outbox.send(backlog, upTo: Self.maxInFlight))
        }
        if backlog.isEmpty, let reason = waitingClose {
            waitingClose = nil
            close(reason)
            return false
        }
        guard !backlog.isEmpty || waitingClose != nil || outbox.inFlight >= Self.maxInFlight else { return true }
        let suspended: Bool = state.withLock { state in
            guard !state.closed, !state.readSuspended else { return false }
            state.readSuspended = true
            readSource.suspend()
            return true
        }
        // The outbox may have drained before the flag above was set, and then told no one: look again.
        if suspended, outbox.inFlight <= Self.resumeAt { resumeReading() }
        return false
    }

    /// `queue` caught up: reading goes on, starting with the backlog (the socket may have nothing new to wake it).
    private func resumeReading() {
        let resumed: Bool = state.withLock { state in
            guard !state.closed, state.readSuspended else { return false }
            state.readSuspended = false
            readSource.resume()
            return true
        }
        if resumed { ioQueue.async { [weak self] in self?.readAvailable() } }
    }
}

/// The messages and the close a ``RemoteLayerChannel`` read, on their way to its queue in order, at most
/// ``RemoteLayerChannel/deliverySlice`` messages a turn of the queue.
final class RemoteLayerChannelOutbox: Sendable {
    private enum Event: Sendable {
        case message(RemoteLayerMessage)
        case close(RemoteLayerChannel.CloseReason)
    }

    private struct Pending: Sendable {
        var events: [Event] = []
        /// Messages sent and not yet handled: the queued ones and the slice being handled.
        var inFlight = 0
        var drainScheduled = false
        var closed = false
        /// After each slice that handled a message, with the messages still in flight.
        var drained: (@Sendable (Int) -> Void)?
    }

    private let pending = OSAllocatedUnfairLock(initialState: Pending())
    private let queue: DispatchQueue
    private let onMessage: @Sendable (RemoteLayerMessage) -> Void
    private let onClose: @Sendable (RemoteLayerChannel.CloseReason) -> Void

    init(queue: DispatchQueue, onMessage: @escaping @Sendable (RemoteLayerMessage) -> Void,
         onClose: @escaping @Sendable (RemoteLayerChannel.CloseReason) -> Void) {
        self.queue = queue
        self.onMessage = onMessage
        self.onClose = onClose
    }

    var inFlight: Int { pending.withLock { $0.inFlight } }

    /// Calls `hook` after each slice that handled a message, with the messages still in flight.
    func whenDrained(_ hook: @escaping @Sendable (Int) -> Void) {
        pending.withLock { $0.drained = hook }
    }

    /// Queues the first of `messages` while fewer than `limit` are in flight; returns how many it took.
    func send(_ messages: [RemoteLayerMessage], upTo limit: Int) -> Int {
        let (taken, schedule): (Int, Bool) = pending.withLock { pending in
            guard !pending.closed else { return (0, false) }
            let taken = min(messages.count, max(0, limit - pending.inFlight))
            guard taken > 0 else { return (0, false) }
            pending.events.append(contentsOf: messages.prefix(taken).map(Event.message))
            pending.inFlight += taken
            return (taken, Self.claimDrain(&pending))
        }
        if schedule { scheduleDrain() }
        return taken
    }

    /// Queues the close after every message already queued; once.
    func close(_ reason: RemoteLayerChannel.CloseReason) {
        let schedule: Bool = pending.withLock { pending in
            guard !pending.closed else { return false }
            pending.closed = true
            pending.events.append(.close(reason))
            return Self.claimDrain(&pending)
        }
        if schedule { scheduleDrain() }
    }

    /// True when the caller is to schedule the drain: none is scheduled yet.
    private static func claimDrain(_ pending: inout Pending) -> Bool {
        guard !pending.drainScheduled else { return false }
        pending.drainScheduled = true
        return true
    }

    /// The queue holds this object until the last slice: a close sent as the channel goes away is still delivered.
    private func scheduleDrain() {
        queue.async { [self] in drain() }
    }

    /// One slice on the queue; the next slice in a later turn.
    private func drain() {
        let slice: [Event] = pending.withLock { pending in
            let count = min(pending.events.count, RemoteLayerChannel.deliverySlice)
            let slice = Array(pending.events.prefix(count))
            pending.events.removeFirst(count)
            return slice
        }
        var count = 0
        for event in slice {
            switch event {
            case .message(let message):
                onMessage(message)
                count += 1
            case .close(let reason):
                onClose(reason)
            }
        }
        let handled = count
        let (inFlight, more, drained): (Int, Bool, (@Sendable (Int) -> Void)?) = pending.withLock { pending in
            pending.inFlight -= handled
            pending.drainScheduled = !pending.events.isEmpty
            return (pending.inFlight, pending.drainScheduled, pending.drained)
        }
        if more { scheduleDrain() }
        if handled > 0 { drained?(inFlight) }
    }
}
