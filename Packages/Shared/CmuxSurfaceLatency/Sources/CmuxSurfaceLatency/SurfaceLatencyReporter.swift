public import CmuxTelemetryUplink
import Foundation
#if canImport(os)
import os
#endif

/// Times a surface and hands the sample to the shared ``LatencyRecorder``.
///
/// One reporter per process (``shared``); tests make their own over a recorder they script.
/// Nothing here runs in the background: ``begin()`` reads the clock, ``finish(_:surface:op:outcome:bytes:)``
/// reads it again and records the duration. The recorder owns everything else: the window, the
/// histogram, the foreground clock and the suspension rule (a duration that spans the app leaving
/// the front is dropped there, so a timer that kept counting while iOS suspended the app never
/// reads as a stall).
public final class SurfaceLatencyReporter: Sendable {
    /// The process's reporter, over ``LatencyRecorder/shared``.
    public static let shared = SurfaceLatencyReporter()

    /// The monotonic clock, nanoseconds (`DispatchTime`'s uptime: no allocation, a few ns).
    public static let systemClock: @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }

    /// A started measurement. Plain values: starting one allocates nothing.
    public struct Token: Sendable, Equatable {
        /// Nanoseconds of the reporter's clock; 0 is never handed out.
        public let start: UInt64
        public var isActive: Bool { start != 0 }
    }

    private let recorder: LatencyRecorder
    private let clock: @Sendable () -> UInt64
    // lint:allow lock - read once per recorded sample from any thread; the region only reads a closure.
    private let contextProvider = OSAllocatedUnfairLock(initialState: ContextProvider())

    private struct ContextProvider: Sendable {
        var read: (@Sendable () -> LatencyContext)?
    }

    public init(recorder: LatencyRecorder = .shared, context: (@Sendable () -> LatencyContext)? = nil,
                clock: @escaping @Sendable () -> UInt64 = SurfaceLatencyReporter.systemClock) {
        self.recorder = recorder
        self.clock = clock
        contextProvider.withLock { $0.read = context }
    }

    /// Says how the link looks now (read once per recorded sample). The app calls this once at
    /// launch; until then samples carry no transport or path.
    public func install(context: (@Sendable () -> LatencyContext)?) {
        contextProvider.withLock { $0.read = context }
    }

    /// The monotonic time now, nanoseconds, from this reporter's clock.
    public func now() -> UInt64 { clock() }

    /// Whether the app is in front (the recorder's foreground clock).
    public var isForeground: Bool { recorder.isForeground }

    /// Starts a measurement.
    public func begin() -> Token {
        // A clock of 0 would read as inactive: never hand one out.
        Token(start: max(clock(), 1))
    }

    /// Ends a measurement and records it. The recorder drops it if it straddled a suspension.
    public func finish(_ token: Token, surface: LatencySurface, op: String, outcome: LatencyOutcome,
                       bytes: Int? = nil) {
        guard token.isActive else { return }
        let end = clock()
        guard end >= token.start else { return }
        emit(surface: surface, op: op, nanos: end - token.start, outcome: outcome, bytes: bytes)
    }

    /// Records a duration measured elsewhere (the terminal meter's timestamps).
    public func emit(surface: LatencySurface, op: String, nanos: UInt64, outcome: LatencyOutcome, bytes: Int? = nil) {
        let context = currentContext()
        recorder.record(surface: surface, op: op, ms: Double(nanos) / 1_000_000, outcome: outcome, context: context)
        if let bytes {
            recorder.record(surface: surface, op: op, context: context, counters: .init(bytes: Double(bytes)))
        }
    }

    /// Records a duration on the wall clock that is meaningful whatever the app's state (a push's
    /// delivery to its opening: the app is usually not in the foreground when the person taps).
    public func emitAcrossSuspension(surface: LatencySurface, op: String, nanos: UInt64, outcome: LatencyOutcome) {
        recorder.recordAcrossSuspension(surface: surface, op: op, ms: Double(nanos) / 1_000_000, outcome: outcome,
                                        context: currentContext())
    }

    /// Counters beside the histogram, tagged with the current link context.
    public func emitSummary(_ summary: SurfaceSummary) {
        recorder.record(surface: summary.surface, op: summary.op, context: currentContext(), counters: summary.counters)
    }

    private func currentContext() -> LatencyContext {
        contextProvider.withLock { $0.read }?() ?? .none
    }
}
