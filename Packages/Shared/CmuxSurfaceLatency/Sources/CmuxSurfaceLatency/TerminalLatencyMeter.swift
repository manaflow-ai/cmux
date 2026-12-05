import Foundation
import os

/// Terminal latency of one terminal page, measured with a handful of timestamps.
///
/// - **Echo** (`terminal_echo`): a key typed to the next output that reaches the screen within
///   ``correlationBound``. A key typed while another still waits is not timed on its own (the
///   oldest waiting key is the sample), so a burst of typing is one sample, not one per key.
/// - **Visible** (`terminal_visible`): the same key to the first frame presented after the engine
///   parsed a batch that began after the echo arrived. An upper bound under a flood (the batch may
///   hold earlier output), and the same rule `TerminalFirstEcho` uses for the launch marks.
/// - **Render** (`terminal_render`): one output batch handed to the engine to its parse
///   completion, one batch in ``renderSampleEvery``.
///
/// Hot path: a key is a clock read, one lock and a few stores; nothing is allocated, logged or
/// dispatched. The sink is called only when an echo, a frame or a sampled batch completes, and
/// counters (keys, outputs, dropped bytes, queue depth) go out with ``flush()``: when the page
/// goes away, and lazily once per ``flushInterval`` from an output.
public final class TerminalLatencyMeter: Sendable {
    /// The longest between a key and the output that counts as its echo.
    public static let correlationBound: UInt64 = 1_000_000_000
    /// The longest between an echo and the frame that shows it before the sample is stale.
    public static let visibleBound: UInt64 = 5_000_000_000
    /// One output batch in this many is timed for ``LatencySurface/terminalRender``.
    public static let renderSampleEvery: UInt8 = 4
    /// Counters go out at most this often from the hot path.
    public static let flushInterval: UInt64 = 60_000_000_000
    /// The `op` of every terminal sample.
    public static let op = "keystroke"

    private struct State {
        /// Clock reading of the oldest key still waiting for output; 0: none.
        var pendingInputAt: UInt64 = 0
        var pendingEpoch: UInt32 = 0
        /// The key whose echo arrived and whose frame is awaited (its key time); 0: none.
        var echoedInputAt: UInt64 = 0
        var echoedEpoch: UInt32 = 0
        /// When that echo's output arrived: a batch that began before it is not the echo's.
        var echoArrivedAt: UInt64 = 0
        var parsedSinceEcho = false
        var renderTick: UInt8 = 0
        var inputs: UInt32 = 0
        var outputs: UInt32 = 0
        var noEcho: UInt32 = 0
        var droppedBytes: UInt64 = 0
        var maxQueueBytes: UInt64 = 0
        var lastFlushAt: UInt64 = 0
    }

    // lint:allow lock - the hot path of every key and output batch; the region only stores a few
    // integers, never allocates or performs I/O.
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let reporter: SurfaceLatencyReporter

    public init(reporter: SurfaceLatencyReporter = .shared) {
        self.reporter = reporter
    }

    /// The person typed (or pressed or pasted) something and the session took it.
    public func keyTyped() {
        let now = reporter.now()
        let epoch = reporter.epoch
        state.withLockUnchecked { state in
            state.inputs &+= 1
            if state.pendingInputAt != 0 {
                if now &- state.pendingInputAt <= Self.correlationBound, state.pendingEpoch == epoch { return }
                // The waiting key never got an output in time.
                state.noEcho &+= 1
            }
            state.pendingInputAt = now
            state.pendingEpoch = epoch
        }
    }

    /// Output reached the screen (the session handed it over, before the screen's queue and pacing).
    public func outputArrived(bytes: Int) {
        guard bytes > 0 else { return }
        let now = reporter.now()
        var echo: (nanos: UInt64, epoch: UInt32)?
        var due = false
        state.withLockUnchecked { state in
            state.outputs &+= 1
            if state.pendingInputAt != 0 {
                let waited = now &- state.pendingInputAt
                if waited <= Self.correlationBound {
                    echo = (waited, state.pendingEpoch)
                    if state.echoedInputAt == 0 || now &- state.echoedInputAt > Self.visibleBound {
                        state.echoedInputAt = state.pendingInputAt
                        state.echoedEpoch = state.pendingEpoch
                        state.echoArrivedAt = now
                        state.parsedSinceEcho = false
                    }
                } else {
                    state.noEcho &+= 1
                }
                state.pendingInputAt = 0
            }
            if state.lastFlushAt == 0 {
                state.lastFlushAt = now
            } else if now &- state.lastFlushAt >= Self.flushInterval {
                due = true
            }
        }
        if let echo {
            reporter.emit(surface: .terminalEcho, op: Self.op, nanos: echo.nanos, outcome: .ok, epoch: echo.epoch)
        }
        if due { flush() }
    }

    /// The screen is about to hand a batch to the engine. Returns the time to give back to
    /// ``batchParsed(since:)``.
    public func batchBegan() -> UInt64 { reporter.now() }

    /// The engine parsed the batch begun at `began`.
    public func batchParsed(since began: UInt64) {
        let now = reporter.now()
        var sampled = false
        state.withLockUnchecked { state in
            if state.echoedInputAt != 0, began >= state.echoArrivedAt { state.parsedSinceEcho = true }
            state.renderTick &+= 1
            sampled = state.renderTick % Self.renderSampleEvery == 0
        }
        if sampled, now >= began {
            reporter.emit(surface: .terminalRender, op: Self.op, nanos: now - began, outcome: .ok)
        }
    }

    /// A frame was presented.
    public func framePresented() {
        let now = reporter.now()
        var visible: (nanos: UInt64, epoch: UInt32)?
        state.withLockUnchecked { state in
            guard state.echoedInputAt != 0, state.parsedSinceEcho else { return }
            let waited = now &- state.echoedInputAt
            if waited <= Self.visibleBound { visible = (waited, state.echoedEpoch) }
            state.echoedInputAt = 0
            state.parsedSinceEcho = false
        }
        if let visible {
            reporter.emit(surface: .terminalVisible, op: Self.op, nanos: visible.nanos, outcome: .ok, epoch: visible.epoch)
        }
    }

    /// The screen's output queue holds `bytes` now: the largest is reported.
    public func queueDepth(bytes: Int) {
        let depth = UInt64(max(0, bytes))
        state.withLockUnchecked { if depth > $0.maxQueueBytes { $0.maxQueueBytes = depth } }
    }

    /// The screen dropped `bytes` of output it was never going to draw (a stale replay).
    public func dropped(bytes: Int) {
        guard bytes > 0 else { return }
        state.withLockUnchecked { $0.droppedBytes &+= UInt64(bytes) }
    }

    /// Sends the counters since the last flush and starts them again. Keys that waited for output
    /// past the bound and are still pending count as having had no echo.
    public func flush() {
        let now = reporter.now()
        let counters = state.withLockUnchecked { state -> (inputs: UInt32, outputs: UInt32, noEcho: UInt32, dropped: UInt64, queue: UInt64) in
            if state.pendingInputAt != 0, now &- state.pendingInputAt > Self.correlationBound {
                state.noEcho &+= 1
                state.pendingInputAt = 0
            }
            defer {
                state.inputs = 0
                state.outputs = 0
                state.noEcho = 0
                state.droppedBytes = 0
                state.maxQueueBytes = 0
                state.lastFlushAt = now
            }
            return (state.inputs, state.outputs, state.noEcho, state.droppedBytes, state.maxQueueBytes)
        }
        guard counters.inputs > 0 || counters.outputs > 0 || counters.dropped > 0 else { return }
        // A key with no output in time is a timeout of the echo: counted, with no duration.
        reporter.emitSummary(SurfaceSummary(
            surface: .terminalEcho, op: Self.op, timeoutCount: Double(counters.noEcho), inputCount: Double(counters.inputs),
            outputCount: Double(counters.outputs), droppedBytes: Double(counters.dropped), maxQueueBytes: Double(counters.queue)))
    }
}
