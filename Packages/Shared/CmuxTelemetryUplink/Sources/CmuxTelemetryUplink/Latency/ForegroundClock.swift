public import Foundation
#if canImport(os)
import os
#endif

/// Whether the app is in front, and how long it has been, on one monotonic clock.
///
/// A suspended app runs no code, but a monotonic clock keeps counting, so a duration measured
/// across a suspension is not time anyone waited on the screen (the classic app's
/// `app_foreground` rule, `mobileNetworkOutcome.ts`). Everything that records a duration
/// (``LatencyRecorder``) or foreground seconds (``FeatureUsage``) asks this clock first:
/// ``scope(forDurationMs:)`` says whether a sample that ends now lies entirely in one foreground
/// stretch, and ``foregroundElapsed()`` is the foreground time that windows are cut by (15
/// minutes of it, never wall time).
///
/// The app tells it about the two transitions (``TelemetryLifecycle`` does, from UIKit); both are
/// idempotent. Nothing here schedules work.
public final class ForegroundClock: Sendable {
    /// The process's clock.
    public static let shared = ForegroundClock()

    /// Where a sample's whole duration lies.
    public enum Scope: Sendable, Equatable {
        /// Entirely within the current foreground stretch: the person could have been waiting.
        case foreground
        /// Entirely within the current background stretch (background work, a push wake).
        case background
        /// It began before the current stretch: the app was suspended or switched in between.
        case spansSuspension
    }

    /// How far a sample's start may precede its stretch's start and still count: clocks that
    /// measured the sample and the stretch differ by that much at most.
    public static let tolerance: TimeInterval = 0.05

    private struct State {
        var isForeground: Bool
        /// Foreground seconds before the current stretch.
        var accumulated: TimeInterval = 0
        /// When the current foreground stretch began (for the elapsed sum).
        var stretchStart: TimeInterval
        /// The earliest start a foreground sample may have: minus infinity until the app has been
        /// in the background once (a launch in front is foreground from process start).
        var foregroundFrom: TimeInterval = -.infinity
        var backgroundFrom: TimeInterval = -.infinity
        var observers: [@Sendable (Bool) -> Void] = []
    }

    private let clock: @Sendable () -> TimeInterval
    // lint:allow lock - tiny field updates and reads, no I/O, never held across a call out.
    private let state: OSAllocatedUnfairLock<State>

    /// Seconds on a monotonic clock that does not count device sleep but does count app suspension.
    public static let systemUptime: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    public init(now: @escaping @Sendable () -> TimeInterval = ForegroundClock.systemUptime, startsInForeground: Bool = true) {
        clock = now
        let start = now()
        state = OSAllocatedUnfairLock(initialState: State(isForeground: startsInForeground, stretchStart: start,
                                                          backgroundFrom: startsInForeground ? .infinity : -.infinity))
    }

    /// Seconds now, on this clock.
    public func now() -> TimeInterval { clock() }

    public var isForeground: Bool { state.withLock { $0.isForeground } }

    /// The app came to the front. Idempotent.
    public func enterForeground() {
        let now = clock()
        let observers = state.withLock { state -> [@Sendable (Bool) -> Void] in
            guard !state.isForeground else { return [] }
            state.isForeground = true
            state.stretchStart = now
            state.foregroundFrom = now
            return state.observers
        }
        for observer in observers { observer(true) }
    }

    /// The app left the front. Idempotent. Observers run after the clock's state is final, so a
    /// flush they make reads the foreground time as it stood at this moment.
    public func enterBackground() {
        let now = clock()
        let observers = state.withLock { state -> [@Sendable (Bool) -> Void] in
            guard state.isForeground else { return [] }
            state.accumulated += max(0, now - state.stretchStart)
            state.isForeground = false
            state.backgroundFrom = now
            return state.observers
        }
        for observer in observers { observer(false) }
    }

    /// Calls `observer(true)` after each entry into the foreground and `observer(false)` after
    /// each entry into the background, on the thread that reported it.
    public func addObserver(_ observer: @escaping @Sendable (Bool) -> Void) {
        state.withLock { $0.observers.append(observer) }
    }

    /// Foreground seconds since the clock began: stops while the app is away.
    public func foregroundElapsed() -> TimeInterval {
        let now = clock()
        return state.withLock { Self.elapsed($0, now: now) }
    }

    /// Where a sample of `durationMs` that ends now lies.
    public func scope(forDurationMs durationMs: Double) -> Scope {
        sample(durationMs: durationMs).scope
    }

    /// The scope of a sample ending now, with the foreground elapsed at this moment, in one read.
    public func sample(durationMs: Double) -> (scope: Scope, elapsed: TimeInterval) {
        let now = clock()
        let start = now - durationMs / 1000
        return state.withLock { state in
            let scope: Scope
            if state.isForeground {
                scope = start >= state.foregroundFrom - Self.tolerance ? .foreground : .spansSuspension
            } else {
                scope = start >= state.backgroundFrom - Self.tolerance ? .background : .spansSuspension
            }
            return (scope, Self.elapsed(state, now: now))
        }
    }

    private static func elapsed(_ state: State, now: TimeInterval) -> TimeInterval {
        state.accumulated + (state.isForeground ? max(0, now - state.stretchStart) : 0)
    }
}
