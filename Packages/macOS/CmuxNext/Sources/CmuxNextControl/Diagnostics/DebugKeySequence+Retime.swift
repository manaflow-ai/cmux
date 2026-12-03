#if DEBUG || CMUX_BENCH_HOOKS
public import AppKit

extension DebugKeySequence.Stamp {
    /// `event` (made from `cgEvent`, one of this sequence's) carrying its intended press time as
    /// `NSEvent.timestamp`, the clock `base_s` is in. On macOS 27 (a fleet Mac, 2026-11-30) AppKit reads a
    /// `CGEvent`'s mach-tick timestamp as nanoseconds: a held Cmd-T's key read ~2,104 s since boot against
    /// `systemUptime`'s ~87,677 s, every `input_age_ms` came out as the machine's uptime, and
    /// `held-new-tab` could pair no act with its key. A key or flags event whose seconds are off by more
    /// than a millisecond is made again at the intended time, its key code, flags, characters and
    /// repeat kept; one already right is returned as is.
    ///
    /// - Parameters:
    ///   - event: `NSEvent(cgEvent: cgEvent)`.
    ///   - cgEvent: The step's event, stamped by ``timestamp(at:)``.
    /// - Returns: The event to post.
    @MainActor public func retimed(_ event: NSEvent, from cgEvent: CGEvent) -> NSEvent {
        retimed(event, seconds: Double(cgEvent.timestamp) / ticksPerSecond)
    }

    /// `event` with `seconds` as its timestamp (``retimed(_:from:)``).
    @MainActor public func retimed(_ event: NSEvent, seconds: Double) -> NSEvent {
        guard seconds > 0, abs(event.timestamp - seconds) > 0.001 else { return event }
        let keyed = event.type == .keyDown || event.type == .keyUp
        guard keyed || event.type == .flagsChanged else { return event }
        return NSEvent.keyEvent(with: event.type, location: event.locationInWindow, modifierFlags: event.modifierFlags,
                                timestamp: seconds, windowNumber: event.windowNumber, context: nil,
                                characters: keyed ? event.characters ?? "" : "",
                                charactersIgnoringModifiers: keyed ? event.charactersIgnoringModifiers ?? "" : "",
                                isARepeat: keyed && event.isARepeat, keyCode: event.keyCode) ?? event
    }
}
#endif
