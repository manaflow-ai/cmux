import Foundation

/// Bounded, demand-driven buffer between an attach connection's reader
/// thread and the terminal view that consumes `events`.
///
/// Backpressure: once armed (after the attach response), the socket's reader
/// stops while more than `highWater` output bytes wait, and resumes below
/// `lowWater`: with a reader gate (``attachReader(pause:resume:)``, the pooled
/// reader, which other sockets share) the socket is paused; without one the
/// calling thread blocks. The socket then stops draining, so the daemon's bounded attach
/// mailbox overflows and it ends the stream with `overflow` instead of the
/// app buffering without limit; the view reattaches from a fresh replay.
/// Replays never block (a 10 MiB replay must not wedge the attach
/// handshake). Consecutive plain output chunks are merged on the way out.
final class TerminalEventQueue: @unchecked Sendable {
    let highWater: Int
    let lowWater: Int
    let mergeLimit: Int
    /// Called on the reader thread, with the lock held, each time a `push`
    /// starts to block above `highWater`. Tests use it to observe
    /// backpressure without timing; it must not block or touch the queue.
    private let onReaderBlocked: (@Sendable () -> Void)?

    // All mutable state is guarded by `condition`.
    private let condition = NSCondition()
    private var items: [TerminalChannelEvent] = []
    private var head = 0
    private var outputBytes = 0
    private var waiter: CheckedContinuation<TerminalChannelEvent?, Never>?
    private var finished = false
    private var armed = false
    /// Pauses and resumes the socket's reader instead of blocking it; nil: `push` blocks.
    private var readerGate: (pause: @Sendable () -> Void, resume: @Sendable () -> Void)?
    /// The reader is paused above `highWater`.
    private var readerPaused = false

    init(highWater: Int = 8 << 20, lowWater: Int = 2 << 20, mergeLimit: Int = 1 << 20,
         onReaderBlocked: (@Sendable () -> Void)? = nil) {
        self.highWater = highWater
        self.lowWater = lowWater
        self.mergeLimit = mergeLimit
        self.onReaderBlocked = onReaderBlocked
    }

    /// Backpressure pauses the socket's reader with `pause` and resumes it with `resume`, instead of blocking
    /// the thread that pushes. Both run with the queue's lock held: they must not touch the queue.
    func attachReader(pause: @escaping @Sendable () -> Void, resume: @escaping @Sendable () -> Void) {
        condition.lock()
        readerGate = (pause, resume)
        condition.unlock()
    }

    /// Enables blocking once the consumer can start draining.
    func arm() {
        condition.lock()
        armed = true
        condition.unlock()
    }

    /// Reader thread. May block while the consumer is behind.
    func push(_ event: TerminalChannelEvent) {
        condition.lock()
        guard !finished else {
            condition.unlock()
            return
        }
        if let waiter {
            self.waiter = nil
            condition.unlock()
            waiter.resume(returning: event)
            return
        }
        items.append(event)
        outputBytes += Self.outputSize(event)
        if armed, !finished, outputBytes > highWater, !readerPaused { onReaderBlocked?() }
        if let readerGate {
            if armed, !finished, outputBytes > highWater, !readerPaused {
                readerPaused = true
                readerGate.pause()
            }
            condition.unlock()
            return
        }
        while armed, !finished, outputBytes > highWater {
            // concurrency-allow: only a queue without a reader gate (tests, a dedicated reader thread) waits here, never the main thread or the shared reader pool; this is the designed backpressure that makes the daemon drop a slow view.
            condition.wait()
        }
        condition.unlock()
    }

    /// Any thread. Queues a small, non-output event without the backpressure wait, so a caller may
    /// hold its own lock across it (a size state is pushed under the lock that orders generations).
    func pushWithoutWaiting(_ event: TerminalChannelEvent) {
        condition.lock()
        guard !finished else {
            condition.unlock()
            return
        }
        if let waiter {
            self.waiter = nil
            condition.unlock()
            waiter.resume(returning: event)
            return
        }
        items.append(event)
        outputBytes += Self.outputSize(event)
        condition.unlock()
    }

    /// Ends the stream after `last` (if any) and anything already queued.
    /// Unblocks a waiting reader.
    func finish(_ last: TerminalChannelEvent? = nil) {
        condition.lock()
        guard !finished else {
            condition.unlock()
            return
        }
        finished = true
        condition.broadcast()
        releaseReader()
        if let waiter {
            self.waiter = nil
            condition.unlock()
            waiter.resume(returning: last)
            return
        }
        if let last { items.append(last) }
        condition.unlock()
    }

    /// Consumer drops the stream: discard everything and release the reader.
    func cancel() {
        condition.lock()
        finished = true
        items.removeAll()
        head = 0
        outputBytes = 0
        condition.broadcast()
        releaseReader()
        let waiter = self.waiter
        self.waiter = nil
        condition.unlock()
        waiter?.resume(returning: nil)
    }

    /// Next event, merging consecutive plain output chunks up to `mergeLimit`.
    func next() async -> TerminalChannelEvent? {
        await withCheckedContinuation { continuation in
            takeOrWait(continuation)
        }
    }

    /// Resumes at once when an event is queued or the stream ended;
    /// otherwise parks the continuation for the next `push`/`finish`.
    private func takeOrWait(_ continuation: CheckedContinuation<TerminalChannelEvent?, Never>) {
        condition.lock()
        if let event = popMerged() {
            condition.unlock()
            continuation.resume(returning: event)
        } else if finished {
            condition.unlock()
            continuation.resume(returning: nil)
        } else {
            waiter = continuation
            condition.unlock()
        }
    }

    var bufferedOutputBytes: Int {
        condition.lock()
        defer { condition.unlock() }
        return outputBytes
    }

    // Caller holds the lock.
    /// Nil when no event is queued.
    private func popMerged() -> TerminalChannelEvent? {
        guard var event = items[checked: head] else { return nil }
        head += 1
        if case .output(var data, nil) = event {
            while data.count < mergeLimit, case .output(let more, nil)? = items[checked: head] {
                data.append(more)
                head += 1
            }
            event = .output(data, colors: nil)
            outputBytes -= data.count
        } else {
            outputBytes -= Self.outputSize(event)
        }
        if head > 256, head * 2 > items.count {
            items.removeFirst(head)
            head = 0
        }
        if outputBytes <= lowWater {
            condition.broadcast()
            releaseReader()
        }
        return event
    }

    // Caller holds the lock.
    /// Resumes a paused reader.
    private func releaseReader() {
        guard readerPaused else { return }
        readerPaused = false
        readerGate?.resume()
    }

    /// The reader is paused for backpressure (tests).
    var isReaderPaused: Bool {
        condition.lock()
        defer { condition.unlock() }
        return readerPaused
    }

    /// Bulk bytes: output and snapshot history. A READY, like a replay,
    /// never blocks the reader (it is one screen, sent before the attach
    /// reply on attach).
    private static func outputSize(_ event: TerminalChannelEvent) -> Int {
        switch event {
        case .output(let data, _): data.count
        case .snapshot(let frame) where frame.phase != .ready: frame.data.count
        default: 0
        }
    }
}
