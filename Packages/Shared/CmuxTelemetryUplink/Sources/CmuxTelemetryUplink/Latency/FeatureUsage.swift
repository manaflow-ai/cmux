public import Foundation
#if canImport(os)
import os
#endif

/// Foreground seconds and session counts per feature, sent as one `usage_window` record per 15
/// minutes of foreground time and when the app enters the background.
///
/// A surface calls ``begin(_:)`` when it comes on screen and ``end(_:)`` when it leaves; calls nest
/// and overlap freely (a file preview over a terminal counts both; two terminals on screen count
/// as one). Seconds accrue on ``ForegroundClock``'s foreground time only, so a suspended app adds
/// nothing. A session is one appearance after the feature was off screen, or the feature still on
/// screen when the app returns to the front. Counters only: no names, ids or content.
///
/// A window closes at the first `begin`, `end` or background entry after its 15 minutes, so
/// nothing runs on a timer. A window with under a second of foreground time and no session sends nothing.
public final class FeatureUsage: Sendable {
    /// The process's tracker.
    public static let shared = FeatureUsage(clock: .shared, submit: { TelemetryUplink.shared.submit($0) })

    /// Foreground time a window covers before it closes.
    public static let windowSeconds: TimeInterval = 15 * 60

    /// The features of the `usage_window` catalog (`<name>_s` seconds, `<name>_sessions` count).
    public enum Feature: String, Sendable, CaseIterable, Hashable {
        case terminal, chat, browser, gui, files, voice
    }

    private struct State {
        var refs: [Feature: Int] = [:]
        var seconds: [Feature: TimeInterval] = [:]
        var sessions: [Feature: Int] = [:]
        /// Foreground elapsed at the last settle of each feature that is on screen.
        var since: [Feature: TimeInterval] = [:]
        var windowStart: TimeInterval
    }

    private let clock: ForegroundClock
    private let submit: @Sendable (TelemetryRecord) -> Void
    // lint:allow lock - begin/end are synchronous from the main actor; the region updates a few counters, never I/O.
    private let state: OSAllocatedUnfairLock<State>

    public init(clock: ForegroundClock, submit: @escaping @Sendable (TelemetryRecord) -> Void, observesClock: Bool = true) {
        self.clock = clock
        self.submit = submit
        state = OSAllocatedUnfairLock(initialState: State(windowStart: clock.foregroundElapsed()))
        if observesClock {
            clock.addObserver { [weak self] foreground in
                if foreground { self?.resumed() } else { self?.flush() }
            }
        }
    }

    /// `feature` came on screen.
    public func begin(_ feature: Feature) {
        let elapsed = clock.foregroundElapsed()
        let due: Bool = state.withLock { state in
            let refs = state.refs[feature, default: 0]
            state.refs[feature] = refs + 1
            if refs == 0 {
                state.since[feature] = elapsed
                state.sessions[feature, default: 0] += 1
            }
            return elapsed - state.windowStart >= Self.windowSeconds
        }
        if due { flush() }
    }

    /// `feature` left the screen. A call with no matching `begin` is ignored.
    public func end(_ feature: Feature) {
        let elapsed = clock.foregroundElapsed()
        let due: Bool = state.withLock { state in
            guard let refs = state.refs[feature], refs > 0 else { return false }
            state.refs[feature] = refs - 1
            if refs == 1 {
                Self.settle(&state, feature, elapsed)
                state.since[feature] = nil
            }
            return elapsed - state.windowStart >= Self.windowSeconds
        }
        if due { flush() }
    }

    /// Sends the window so far and starts the next one from now. Features still on screen keep
    /// accruing into it.
    public func flush() {
        let elapsed = clock.foregroundElapsed()
        let (usage, windowMs) = state.withLock { state -> ([Feature: (seconds: TimeInterval, sessions: Int)], Int) in
            for feature in state.since.keys { Self.settle(&state, feature, elapsed) }
            let windowMs = Int(max(0, elapsed - state.windowStart) * 1000)
            var usage: [Feature: (seconds: TimeInterval, sessions: Int)] = [:]
            for feature in Feature.allCases {
                let seconds = state.seconds[feature] ?? 0
                let sessions = state.sessions[feature] ?? 0
                if seconds > 0 || sessions > 0 { usage[feature] = (seconds, sessions) }
            }
            state.seconds = [:]
            state.sessions = [:]
            state.windowStart = elapsed
            return (usage, windowMs)
        }
        guard windowMs >= 1000 || !usage.isEmpty else { return }
        var fields: [String: TelemetryRecord.Field] = ["foreground_s": .number(Self.tenths(Double(windowMs) / 1000))]
        for (feature, value) in usage {
            fields[feature.rawValue + "_s"] = .number(Self.tenths(value.seconds))
            fields[feature.rawValue + "_sessions"] = .number(Double(value.sessions))
        }
        submit(TelemetryRecord(kind: .usageWindow, at: Date(), windowMs: windowMs, fields: fields))
    }

    /// The app came back to the front: what is still on screen is a new session.
    private func resumed() {
        let elapsed = clock.foregroundElapsed()
        state.withLock { state in
            state.windowStart = elapsed
            for (feature, refs) in state.refs where refs > 0 {
                state.since[feature] = elapsed
                state.sessions[feature, default: 0] += 1
            }
        }
    }

    private static func settle(_ state: inout State, _ feature: Feature, _ elapsed: TimeInterval) {
        guard let since = state.since[feature] else { return }
        state.seconds[feature, default: 0] += max(0, elapsed - since)
        state.since[feature] = elapsed
    }

    private static func tenths(_ seconds: Double) -> Double { (seconds * 10).rounded() / 10 }

    /// One place a person looks at, which shows at most one feature at a time: a workspace's
    /// selected tab. Setting a feature ends the previous one; `nil`, or the slot going away,
    /// ends it.
    public final class Slot: Sendable {
        private let usage: FeatureUsage
        // lint:allow lock - one optional value, set from the main actor.
        private let current = OSAllocatedUnfairLock<Feature?>(initialState: nil)

        public init(_ usage: FeatureUsage = .shared) { self.usage = usage }

        public func show(_ feature: Feature?) {
            let (changed, previous) = current.withLock { current -> (Bool, Feature?) in
                let previous = current
                current = feature
                return (previous != feature, previous)
            }
            guard changed else { return }
            if let previous { usage.end(previous) }
            if let feature { usage.begin(feature) }
        }

        deinit {
            if let feature = current.withLock({ $0 }) { usage.end(feature) }
        }
    }
}
