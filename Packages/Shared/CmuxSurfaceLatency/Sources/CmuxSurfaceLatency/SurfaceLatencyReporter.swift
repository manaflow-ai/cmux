import Foundation
import os

/// Times a surface and hands the sample to the installed ``LatencySink``.
///
/// One reporter per process (``shared``); tests make their own with a fake clock. Nothing here
/// runs in the background: ``begin()`` reads the clock, ``finish(_:surface:op:outcome:bytes:)``
/// reads it again and calls the sink, which records into memory.
///
/// Suspension: the app tells the reporter when it leaves or enters the foreground
/// (``setForeground(_:)``). Each change starts a new epoch; a sample whose epoch changed between
/// ``begin()`` and ``finish`` straddled a suspension and is dropped, and nothing is sampled while
/// the app is in the background (a timer that kept running while iOS suspended the app would
/// otherwise read as a stall).
public final class SurfaceLatencyReporter: Sendable {
    /// The process's reporter. Nothing is recorded until the app calls ``install(sink:context:)``.
    public static let shared = SurfaceLatencyReporter()

    /// The monotonic clock, nanoseconds (`DispatchTime`'s uptime: no allocation, a few ns).
    public static let systemClock: @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }

    /// A started measurement. Plain values: starting one allocates nothing.
    public struct Token: Sendable, Equatable {
        /// Nanoseconds of the reporter's clock; 0 when nothing is installed.
        public let start: UInt64
        public let epoch: UInt32
        public var isActive: Bool { start != 0 }
        static let inactive = Token(start: 0, epoch: 0)
    }

    private struct State {
        var sink: (any LatencySink)?
        var context: (@Sendable () -> LatencyContext)?
        var epoch: UInt32 = 0
        var foreground = true
    }

    // lint:allow lock - begin() and finish() are synchronous from any thread (a key press, a
    // request on an actor); the region only reads or writes a few words, never I/O.
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let clock: @Sendable () -> UInt64

    public init(sink: (any LatencySink)? = nil, context: (@Sendable () -> LatencyContext)? = nil,
                clock: @escaping @Sendable () -> UInt64 = SurfaceLatencyReporter.systemClock) {
        self.clock = clock
        state.withLock {
            $0.sink = sink
            $0.context = context
        }
    }

    /// Sets where samples go and how the link looks now (the context is read once per recorded
    /// sample). The app calls this once at launch; until then the reporter is off.
    public func install(sink: (any LatencySink)?, context: (@Sendable () -> LatencyContext)? = nil) {
        state.withLock {
            $0.sink = sink
            $0.context = context
        }
    }

    /// Whether a sink is installed.
    public var isEnabled: Bool { state.withLock { $0.sink != nil } }

    /// The monotonic time now, nanoseconds, from this reporter's clock.
    public func now() -> UInt64 { clock() }

    /// The app entered (true) or left (false) the foreground. Every change starts a new epoch.
    public func setForeground(_ foreground: Bool) {
        state.withLock {
            guard $0.foreground != foreground else { return }
            $0.foreground = foreground
            $0.epoch &+= 1
        }
    }

    /// The current epoch and whether the app is in the foreground.
    public var epoch: UInt32 { state.withLock { $0.epoch } }
    public var isForeground: Bool { state.withLock { $0.foreground } }

    /// Starts a measurement. Inactive (and free to ignore) when no sink is installed or the app is
    /// not in the foreground.
    public func begin() -> Token {
        let (enabled, foreground, epoch) = state.withLock { ($0.sink != nil, $0.foreground, $0.epoch) }
        guard enabled, foreground else { return .inactive }
        // A clock of 0 would read as inactive: never hand one out.
        return Token(start: max(clock(), 1), epoch: epoch)
    }

    /// Ends a measurement and records it, unless it straddled a suspension.
    public func finish(_ token: Token, surface: LatencySurface, op: String, outcome: LatencyOutcome,
                       bytes: Int? = nil) {
        guard token.isActive else { return }
        let end = clock()
        guard end >= token.start else { return }
        emit(surface: surface, op: op, nanos: end - token.start, outcome: outcome, epoch: token.epoch, bytes: bytes)
    }

    /// Records a duration measured elsewhere (the terminal meter's timestamps). Dropped when the
    /// app is in the background, or when `epoch` is not the current one.
    public func emit(surface: LatencySurface, op: String, nanos: UInt64, outcome: LatencyOutcome,
                     epoch: UInt32? = nil, bytes: Int? = nil) {
        let (sink, provider, foreground, current) = state.withLock { ($0.sink, $0.context, $0.foreground, $0.epoch) }
        guard let sink, foreground, epoch.map({ $0 == current }) ?? true else { return }
        var context = provider?() ?? .unknown
        context.appForeground = true
        sink.record(surface: surface, op: op, ms: Double(nanos) / 1_000_000, outcome: outcome, context: context)
        if let bytes {
            sink.recordSummary(SurfaceSummary(surface: surface, op: op, context: context, bytes: Double(bytes)))
        }
    }

    /// Records a duration that is meaningful whatever the app's state, tagged with it (a push's
    /// delivery to its opening: the app is usually not in the foreground when the person taps).
    public func emitAnyState(surface: LatencySurface, op: String, nanos: UInt64, outcome: LatencyOutcome) {
        let (sink, provider, foreground) = state.withLock { ($0.sink, $0.context, $0.foreground) }
        guard let sink else { return }
        var context = provider?() ?? .unknown
        context.appForeground = foreground
        sink.record(surface: surface, op: op, ms: Double(nanos) / 1_000_000, outcome: outcome, context: context)
    }

    /// Counters beside the histogram, tagged with the current link context.
    public func emitSummary(_ summary: SurfaceSummary) {
        let (sink, provider, foreground) = state.withLock { ($0.sink, $0.context, $0.foreground) }
        guard let sink, foreground else { return }
        var summary = summary
        var context = provider?() ?? .unknown
        context.appForeground = true
        summary.context = context
        sink.recordSummary(summary)
    }
}
