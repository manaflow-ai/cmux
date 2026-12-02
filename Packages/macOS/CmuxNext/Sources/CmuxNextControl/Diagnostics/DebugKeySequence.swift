#if DEBUG || CMUX_BENCH_HOOKS
public import CoreGraphics
public import CmuxNextSettings

/// A `debug.key {"sequence": [...]}` planned (DEBUG builds): each step's key event, its offset from
/// the sequence's start, and the event built for it, stamped with its intended press time.
///
/// Building is separate from posting, so tests check the events with no app; a
/// ``DebugKeySequencePlayer`` plays them. A step is `{"key_code": 30, "down": true, "after_ms": 5}`;
/// `"repeat": true` marks a key-down as a held key's auto-repeat (`NSEvent.isARepeat`). A modifier
/// key is a flags-changed event, and every event carries the modifiers held at that point:
///
/// ```swift
/// let sequence = DebugKeySequence([["key_code": 55, "down": true], ["key_code": 13, "down": true, "after_ms": 10]])
/// let stamp = DebugKeySequence.Stamp(base: probe.timestamp, ticksPerSecond: Double(probe.timestamp) / seconds)
/// let event = sequence?.event(sequence!.steps[1], stamp: stamp, source: nil)  // Cmd-W, 10 ms after the start
/// ```
public struct DebugKeySequence: Sendable, Equatable {
    /// One planned event: what to post and its offset from the sequence's start.
    public struct Step: Sendable, Equatable {
        /// The virtual key code.
        public let keyCode: CGKeyCode
        /// Key down (true) or up.
        public let down: Bool
        /// A modifier key: posted as a flags-changed event.
        public let isModifier: Bool
        /// The modifiers held once this step happened.
        public let flags: CGEventFlags
        /// A held key's auto-repeat (key-downs only).
        public let isRepeat: Bool
        /// When the step happens, from the sequence's start (the sum of the gaps so far).
        public let offset: Duration
    }

    /// How a sequence's events reach the window the call named (`key_window`); the reply's `delivery`.
    ///
    /// A never-activated app's window (`CMUX_NEXT_NO_ACTIVATE=1`) does not become key on macOS 27: the call is
    /// refused, or with `"address_when_inactive": true` each event names that window and the app's dispatch
    /// routes it there. Only the key router's shortcuts act on such an event: a key the router leaves needs a
    /// real key window.
    public enum Delivery: String, Sendable, Equatable {
        /// The window is the app's key window: the events take a real key's whole path.
        case keyWindow = "key_window"
        /// No window can be key (the app is not active) and the call allowed it: each event names the
        /// window itself, and the app's dispatch routes it there.
        case addressed

        /// The delivery for a window after it was asked to become key, or nil: the call is refused.
        ///
        /// A window that did not become key in an active app is a fault (another window holds the
        /// keys), so it is refused whatever the call allows.
        ///
        /// - Parameters:
        ///   - becameKey: The window is now the app's key window.
        ///   - appActive: The app is the active app.
        ///   - addressWhenInactive: The call's `address_when_inactive`.
        public init?(becameKey: Bool, appActive: Bool, addressWhenInactive: Bool) {
            if becameKey { self = .keyWindow } else if addressWhenInactive, !appActive { self = .addressed } else { return nil }
        }
    }

    /// The event system's clock for one sequence: the start in its own ticks and its ticks per second.
    ///
    /// `CGEventTimestamp` is documented as nanoseconds, yet it follows the HID clock, whose ticks are
    /// not nanoseconds on every Mac; a fresh event's timestamp and the seconds AppKit reads from it
    /// give both.
    public struct Stamp: Sendable, Equatable {
        /// The sequence's start, in event ticks.
        public let base: CGEventTimestamp
        /// Event ticks per second.
        public let ticksPerSecond: Double

        /// A clock that starts at `base` ticks and runs at `ticksPerSecond`.
        ///
        /// - Parameters:
        ///   - base: The sequence's start, in event ticks.
        ///   - ticksPerSecond: Event ticks per second.
        public init(base: CGEventTimestamp, ticksPerSecond: Double) {
            self.base = base
            self.ticksPerSecond = ticksPerSecond
        }

        /// The clock for a sequence that starts now: a fresh probe event's own ticks and the seconds AppKit reads
        /// from it, or, when the probe carries no timestamp (macOS 27, 2026-10-31: every sequence was refused),
        /// the host's mach ticks now at the timebase's rate (the HID clock event timestamps follow).
        ///
        /// - Parameters:
        ///   - probeTimestamp: A fresh probe event's `timestamp`.
        ///   - probeSeconds: The seconds AppKit reads from that probe (`NSEvent.timestamp`), nil without one.
        ///   - hostTicks: `mach_absolute_time()` now.
        ///   - timebaseNumer: `mach_timebase_info` numerator (nanoseconds per tick, times `timebaseDenom`).
        ///   - timebaseDenom: `mach_timebase_info` denominator.
        /// - Returns: The start, or nil when neither clock is usable.
        public static func start(probeTimestamp: CGEventTimestamp, probeSeconds: Double?, hostTicks: UInt64,
                                 timebaseNumer: UInt32, timebaseDenom: UInt32) -> Stamp? {
            if probeTimestamp > 0, let probeSeconds, probeSeconds > 0 {
                return Stamp(base: probeTimestamp, ticksPerSecond: Double(probeTimestamp) / probeSeconds)
            }
            guard hostTicks > 0, timebaseNumer > 0, timebaseDenom > 0 else { return nil }
            return Stamp(base: hostTicks, ticksPerSecond: 1e9 * Double(timebaseDenom) / Double(timebaseNumer))
        }

        /// ``start(probeTimestamp:probeSeconds:hostTicks:timebaseNumer:timebaseDenom:)`` with this host's
        /// mach clock now.
        ///
        /// - Parameters:
        ///   - probeTimestamp: A fresh probe event's `timestamp`.
        ///   - probeSeconds: The seconds AppKit reads from that probe, nil without one.
        /// - Returns: The start, or nil when neither clock is usable.
        public static func start(probeTimestamp: CGEventTimestamp, probeSeconds: Double?) -> Stamp? {
            var timebase = mach_timebase_info_data_t()
            mach_timebase_info(&timebase)
            return start(probeTimestamp: probeTimestamp, probeSeconds: probeSeconds, hostTicks: mach_absolute_time(),
                         timebaseNumer: timebase.numer, timebaseDenom: timebase.denom)
        }

        /// The event timestamp `offset` after the start.
        ///
        /// - Parameter offset: The time since the sequence's start.
        /// - Returns: The timestamp in event ticks, or nil when it is past what a timestamp holds.
        public func timestamp(at offset: Duration) -> CGEventTimestamp? {
            guard let ticks = CGEventTimestamp(exactly: (seconds(offset) * ticksPerSecond).rounded()) else { return nil }
            let (stamp, overflow) = base.addingReportingOverflow(ticks)
            return overflow ? nil : stamp
        }
    }

    private static let modifierFlags: [CGKeyCode: CGEventFlags] = [
        55: .maskCommand, 54: .maskCommand, 56: .maskShift, 60: .maskShift,
        59: .maskControl, 62: .maskControl, 58: .maskAlternate, 61: .maskAlternate,
    ]

    /// The planned steps, in order.
    public let steps: [Step]

    /// When the last step lands, from the start (the sum of the gaps).
    public var duration: Duration { steps.last?.offset ?? .zero }

    /// ``duration`` in seconds.
    public var durationSeconds: Double { seconds(duration) }

    /// The reply of a `debug.key` sequence call that scheduled this plan.
    ///
    /// - Parameters:
    ///   - stamp: The sequence's clock: `base_s` is its start in `NSEvent.timestamp`'s seconds since boot.
    ///   - keyWindow: The call's `key_window`, nil without one.
    ///   - delivery: How the events reach that window.
    /// - Returns: `scheduled` (the number of steps), `base_s`, `duration_ms`, `key_window` and `delivery`.
    public func scheduledReply(stamp: Stamp, keyWindow: String?, delivery: Delivery) -> JSONValue {
        .object(["scheduled": .number(Double(steps.count)), "base_s": .number(Double(stamp.base) / stamp.ticksPerSecond),
                 "duration_ms": .number(durationSeconds * 1000), "key_window": keyWindow.map(JSONValue.string) ?? .null,
                 "delivery": .string(delivery.rawValue)])
    }

    /// The plan of `json`'s steps.
    ///
    /// - Parameter json: The `sequence` steps of a `debug.key` request.
    /// - Returns: nil when a step has no `key_code` or `down`, a key code that is not a virtual key
    ///   code, or a negative or non-finite `after_ms`.
    public init?(_ json: [JSONValue]) {
        var flags: CGEventFlags = []
        var offset = Duration.zero
        var planned: [Step] = []
        for step in json {
            guard let code = step["key_code"]?.intValue.flatMap(CGKeyCode.init(exactly:)),
                  let down = step["down"]?.boolValue else { return nil }
            let after = step["after_ms"]?.doubleValue ?? 0
            guard after.isFinite, after >= 0 else { return nil }
            offset += .milliseconds(after)
            let modifier = Self.modifierFlags[code]
            if let modifier { if down { flags.insert(modifier) } else { flags.remove(modifier) } }
            planned.append(Step(keyCode: code, down: down, isModifier: modifier != nil, flags: flags,
                                isRepeat: down && step["repeat"]?.boolValue == true, offset: offset))
        }
        steps = planned
    }

    /// The event of `step`, stamped at its intended press time: as with a hardware key, whose
    /// timestamp is set at HID time, an event that waits behind a busy main thread carries that wait
    /// in its input age.
    ///
    /// - Parameters:
    ///   - step: One of ``steps``.
    ///   - stamp: The sequence's start in the event system's clock.
    ///   - source: The event source (its layout fills in the characters, as for hardware).
    /// - Returns: The event, or nil when the system could not make one or its time is past what a
    ///   timestamp holds.
    public func event(_ step: Step, stamp: Stamp, source: CGEventSource?) -> CGEvent? {
        guard let timestamp = stamp.timestamp(at: step.offset),
              let event = CGEvent(keyboardEventSource: source, virtualKey: step.keyCode, keyDown: step.down) else { return nil }
        if step.isModifier { event.type = .flagsChanged }
        event.flags = step.flags
        if step.isRepeat { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        event.timestamp = timestamp
        return event
    }
}

/// `duration` in seconds (never negative: the gaps add up from zero).
private func seconds(_ duration: Duration) -> Double {
    let (whole, attoseconds) = duration.components
    return max(0, Double(whole) + Double(attoseconds) / 1e18)
}
#endif
