import Darwin
import Dispatch
import Foundation
import os

/// One end of the protocol's socket (a `socketpair` end, or a connected Unix socket): reads with a dispatch source,
/// writes without blocking. Event-driven both ways: no thread waits in `read`, no timer polls.
///
/// Bounded both ways. Bytes the peer has not read yet queue here up to ``maxPending``; past that the peer has stopped
/// reading (hung, or stuck in a loop) and the channel closes with ``CloseReason/peerStoppedReading``. A line past
/// ``RemoteLayerFraming/maxLine`` or a line that is no message closes it with ``CloseReason/protocolError(_:)``.
/// `onMessage` and `onClose` run on `queue`; `onClose` runs once.
// crash-allow: mutable state is the lock's `State`; `framing` is touched on `ioQueue` only, the rest is immutable
public final class RemoteLayerChannel: @unchecked Sendable {
    /// 4 MiB of unread messages: thousands of input events, or a large drop.
    public static let maxPending = 4 * 1024 * 1024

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
        var closed = false
    }

    private let state: OSAllocatedUnfairLock<State>
    private let ioQueue: DispatchQueue
    private let deliveryQueue: DispatchQueue
    private let readSource: any DispatchSourceRead
    private let writeSource: any DispatchSourceWrite
    private var framing = RemoteLayerFraming()  // touched on ioQueue only
    private let onMessage: @Sendable (RemoteLayerMessage) -> Void
    private let onClose: @Sendable (CloseReason) -> Void
    private let peek: (@Sendable (RemoteLayerMessage) -> Void)?

    /// Takes ownership of `fd` and starts reading. `queue` gets the messages and the close. `peek` sees each message
    /// as soon as it is read, on the channel's own queue, before `queue` gets it: for a reader that waits on `queue`'s
    /// thread for a reply (a pane holding a resize for its helper).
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
        deliveryQueue = queue
        self.onMessage = onMessage
        self.onClose = onClose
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

    /// Closes the channel: the peer reads end of stream. Idempotent; `onClose` runs once, with the first reason.
    public func close(_ reason: CloseReason = .closedHere) {
        let first: Bool = state.withLock { state in
            guard !state.closed else { return false }
            state.closed = true
            // A suspended source must be resumed before it can be cancelled.
            if !state.writeSourceRunning { writeSource.resume() }
            state.writeSourceRunning = true
            return true
        }
        guard first else { return }
        readSource.cancel()
        writeSource.cancel()
        let onClose = onClose
        deliveryQueue.async { onClose(reason) }
    }

    public var isClosed: Bool { state.withLock { $0.closed } }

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
            return nil
        }
        if let failed { close(failed) }
    }

    private func readAvailable() {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let fd = state.withLock { $0.closed ? -1 : $0.fd }
            guard fd >= 0 else { return }
            let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                var messages: [RemoteLayerMessage] = []
                let failure: RemoteLayerFraming.Failure?
                do {
                    try framing.feed(Data(chunk[0..<count]), into: &messages)
                    failure = nil
                } catch {
                    failure = error
                }
                // The messages before a bad line are delivered, then the close: what arrives never depends on how
                // the bytes were split into reads.
                if !messages.isEmpty {
                    if let peek { messages.forEach(peek) }
                    let onMessage = onMessage
                    let delivered = messages
                    deliveryQueue.async { delivered.forEach(onMessage) }
                }
                if let failure {
                    close(.protocolError(failure == .lineTooLong ? "a line longer than \(RemoteLayerFraming.maxLine) bytes" : "\(failure)"))
                    return
                }
                continue
            }
            if count == 0 { close(.endOfStream); return }
            if errno == EAGAIN { return }
            if errno == EINTR { continue }
            close(.ioError(errno))
            return
        }
    }
}
