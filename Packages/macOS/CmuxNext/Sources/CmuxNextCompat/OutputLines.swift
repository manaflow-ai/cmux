import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The process's own lines on one descriptor (standard error in the app), written by one serial queue in the
/// order they were handed over, never on the caller's thread.
///
/// A write to standard error waits whenever what is behind it is slow: a file on a busy disk, a pipe whose reader
/// lags or stopped. `NotificationCenterService.note` wrote one line per arriving notification from the main actor,
/// and under the large-session benchmark, where the app's output is a file and 200 chats stream, one such write
/// held the main thread for 205 ms. Behind a pipe nobody reads the main thread stops for good once the pipe's
/// 64 KiB are full. So a caller only queues the line's bytes, under a lock held for one append or for the writer's
/// O(1) take of the batch, and goes on.
///
/// - Order: one queue, and one `write(2)` call per line as before, so a line stays whole among the descriptor's
///   other writers and the lines arrive in the order they were handed over. A reader sees a line a moment after
///   the call that wrote it returned, not before it returned.
/// - Bound: at most ``capacity`` bytes wait (queued or in the writer's hands). A line that does not fit is dropped,
///   the newest, so what the reader gets stays in order with one gap. It is counted in ``Counts/dropped``, and
///   after the lines that were waiting the writer says so in the stream:
///   `cmux: output dropped lines=<n> bytes=<b>`.
/// - Quit: the quit awaits ``settled()`` as one of its steps, under that step's limit, so the last lines are
///   written before the process ends and a reader that stopped cannot hold the quit; what it could not write stays
///   in ``Counts/waiting``.
/// - A crash or a forced exit loses the lines still queued: ``waits`` says how long a line waits (microseconds
///   while the descriptor takes writes at once). A line that must be on the descriptor before the process ends
///   on purpose (a fatal error's, a usage error's before `exit`) is not for this writer: write it there, on that
///   thread.
/// - A write the descriptor refuses (its reader is gone, it is closed) drops that line and counts it in
///   ``Counts/failed``. `FileHandle.write(_:)`, which the call sites used before, raised an exception there.
///
/// The app makes one for standard error at launch (`AppEnvironment.output`) and hands it to what writes lines:
/// one writer for the process, as the descriptor is one.
///
/// ```swift
/// let output = OutputLines()
/// output.write("notification note: \(line)")
/// await output.settled()
/// ```
public nonisolated final class OutputLines: Sendable {
    /// What a writer did so far.
    public struct Counts: Sendable, Equatable {
        /// Lines the descriptor took whole.
        public var written = 0
        /// Lines not queued, because ``OutputLines/capacity`` bytes were waiting.
        public var dropped = 0
        /// Lines the descriptor refused.
        public var failed = 0
        /// Lines queued or in the writer's hands, not written yet.
        public var waiting = 0
        /// The bytes of ``waiting``.
        public var waitingBytes = 0

        public init(written: Int = 0, dropped: Int = 0, failed: Int = 0, waiting: Int = 0, waitingBytes: Int = 0) {
            (self.written, self.dropped, self.failed, self.waiting, self.waitingBytes) = (written, dropped, failed, waiting, waitingBytes)
        }
    }

    /// How long the written lines waited, from the hand-over to the end of their write: a line still in the queue
    /// when the process is ended at once (a crash, a forced exit) is lost, so this is how far behind the stream
    /// can be.
    public struct Waits: Sendable, Equatable {
        /// The buckets' upper bounds, in microseconds; the last bucket has none.
        public static let bounds: [UInt64] = [100, 250, 500, 1_000, 2_500, 5_000, 10_000, 25_000, 50_000, 100_000, 250_000, 500_000, 1_000_000]
        /// Lines by wait: `lines[i]` waited at most `bounds[i]` microseconds and more than the bound before it.
        public var lines = [Int](repeating: 0, count: Waits.bounds.count + 1)
        /// The longest wait, in microseconds.
        public var longest: UInt64 = 0

        public init() {}

        /// Counts one line that waited `microseconds`.
        public mutating func add(_ microseconds: UInt64) {
            lines[Waits.bounds.firstIndex { microseconds <= $0 } ?? Waits.bounds.count] += 1
            longest = max(longest, microseconds)
        }

        /// What `fraction` of the lines waited at most, in microseconds: their bucket's bound (``longest`` when it
        /// is smaller, or in the last bucket); 0 before the first line.
        public func atMost(_ fraction: Double) -> UInt64 {
            let total = lines.reduce(0, +)
            guard total > 0 else { return 0 }
            var seen = 0
            for (index, count) in lines.enumerated() {
                seen += count
                if Double(seen) >= fraction * Double(total) {
                    return index < Waits.bounds.count ? min(Waits.bounds[index], longest) : longest
                }
            }
            return longest
        }
    }

    private struct Line: Sendable {
        var bytes: Data
        /// When it was handed over (`DispatchTime` uptime, nanoseconds).
        var since: UInt64
    }

    private struct State: Sendable {
        var lines: [Line] = []
        /// Drops since the last batch was taken: they came after the lines of that batch.
        var droppedLines = 0
        var droppedBytes = 0
        /// A drain is scheduled or running: the next line rides on it.
        var draining = false
        var counts = Counts()
        var waits = Waits()
    }

    /// Bytes waiting at most, by default: about 10,000 lines of the notification log.
    public static let defaultCapacity = 1 << 20

    /// Bytes that wait at most before a line is dropped.
    public let capacity: Int
    private let descriptor: Int32
    private let state = Mutex(State())
    private let writer = DispatchQueue(label: "com.cmuxterm.app.next.output-lines", qos: .utility)

    /// - Parameters:
    ///   - descriptor: Where the lines go: this process's standard error (descriptor 2) unless a test passes its
    ///     own. The writer never closes it.
    ///   - capacity: Bytes that wait at most (at least 1; a line longer than it is dropped).
    public init(descriptor: Int32 = 2, capacity: Int = OutputLines.defaultCapacity) {
        self.descriptor = descriptor
        self.capacity = max(1, capacity)
    }

    /// What this writer did so far.
    public var counts: Counts { state.withLock { $0.counts } }

    /// How long its written lines waited.
    public var waits: Waits { state.withLock { $0.waits } }

    /// ``counts`` and ``waits`` as numbers for a debug report (`debug.notifications`' `output`); waits in milliseconds.
    public var report: [String: Double] {
        let (counts, waits) = state.withLock { ($0.counts, $0.waits) }
        return [
            "written": Double(counts.written), "dropped": Double(counts.dropped), "failed": Double(counts.failed),
            "waiting": Double(counts.waiting), "waiting_bytes": Double(counts.waitingBytes),
            "wait_p50_ms": Double(waits.atMost(0.5)) / 1_000, "wait_p99_ms": Double(waits.atMost(0.99)) / 1_000,
            "wait_max_ms": Double(waits.longest) / 1_000,
        ]
    }

    /// Queues `line` and a newline, and returns at once: the write happens on the writer's queue.
    public func write(_ line: String) {
        var bytes = Data(line.utf8)
        bytes.append(0x0A)
        let schedule = state.withLock { state -> Bool in
            guard state.counts.waitingBytes + bytes.count <= capacity else {
                state.droppedLines += 1
                state.droppedBytes += bytes.count
                state.counts.dropped += 1
                return false
            }
            state.lines.append(Line(bytes: bytes, since: DispatchTime.now().uptimeNanoseconds))
            state.counts.waiting += 1
            state.counts.waitingBytes += bytes.count
            guard !state.draining else { return false }
            state.draining = true
            return true
        }
        if schedule { writer.async { self.drain() } }
    }

    /// Returns, holding no thread, once every line handed over before this call was written (or refused): for the
    /// quit, which bounds the wait with its own step limit. While the reader is not reading this does not return.
    public func settled() async {
        // Nothing is queued or draining: every prior line and drop notice has already finished writing, so return at
        // once without a utility-QoS queue hop that can stall past the quit budget under CPU contention.
        if state.withLock({ !$0.draining && $0.lines.isEmpty && $0.droppedLines == 0 }) { return }
        // The queue is serial: this runs after the drain that holds those lines.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in writer.async { done.resume() } }
    }

    /// Writes every queued line, oldest first, until none is left; the next line queued after that schedules a
    /// drain of its own. A batch's drops follow it: they all came after the lines it holds.
    private func drain() {
        while let batch = take() {
            for line in batch.lines {
                let taken = put(line.bytes)
                let now = DispatchTime.now().uptimeNanoseconds
                state.withLock { state in
                    if taken {
                        state.counts.written += 1
                        state.waits.add((now > line.since ? now - line.since : 0) / 1_000)
                    } else {
                        state.counts.failed += 1
                    }
                    state.counts.waiting -= 1
                    state.counts.waitingBytes -= line.bytes.count
                }
            }
            if batch.droppedLines > 0 {
                _ = put(Data("cmux: output dropped lines=\(batch.droppedLines) bytes=\(batch.droppedBytes)\n".utf8))
            }
        }
    }

    /// The queued lines and the drops since the last batch, or nil with the drain marked over when there is neither
    /// (in the same lock, so a line queued after it schedules a new drain).
    private func take() -> (lines: [Line], droppedLines: Int, droppedBytes: Int)? {
        state.withLock { state -> (lines: [Line], droppedLines: Int, droppedBytes: Int)? in
            guard !state.lines.isEmpty || state.droppedLines > 0 else {
                state.draining = false
                return nil
            }
            let taken = (lines: state.lines, droppedLines: state.droppedLines, droppedBytes: state.droppedBytes)
            state.lines = []
            state.droppedLines = 0
            state.droppedBytes = 0
            return taken
        }
    }

    /// Writes all of `bytes` with as few `write(2)` calls as the descriptor allows (one, unless it takes a part).
    /// On the writer's queue only: this is the call that may wait.
    ///
    /// - Returns: False when the descriptor refused them.
    private func put(_ bytes: Data) -> Bool {
        bytes.withUnsafeBytes { buffer -> Bool in
            var offset = 0
            while offset < buffer.count {
                let sent = blockingWrite(descriptor, buffer.baseAddress.map { $0 + offset }, buffer.count - offset)
                if sent > 0 {
                    offset += sent
                } else if sent < 0, errno == EINTR {
                    continue
                } else if sent < 0, errno == EAGAIN {
                    // A descriptor someone made non-blocking (a terminal shared with a shell): wait here for room.
                    var room = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                    // concurrency-allow: on the writer's own queue, never the caller's thread; it waits as a blocking write would
                    if poll(&room, 1, -1) < 0, errno != EINTR { return false }
                } else {
                    return false
                }
            }
            return true
        }
    }
}
