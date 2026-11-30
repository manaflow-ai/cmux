#if DEBUG || CMUX_BENCH_HOOKS
public import AppKit

extension NSEvent {
    /// This key event (key-down, key-up or flags-changed) as the same key in `window`: same key code,
    /// modifiers, characters and repeat flag, with `window` as its window and `timestamp` as its time.
    ///
    /// A key event made from a `CGEvent` names no window: AppKit gives it to the key window, and an app that
    /// was never activated has none on macOS 27. `debug.key {"sequence", "address_when_inactive": true}` posts
    /// each of its events addressed like this, so the app's dispatch (`keyWindow ?? event.window`) routes it
    /// to the window the call named.
    ///
    /// - Parameters:
    ///   - window: The window the key is for.
    ///   - timestamp: The key's press time in seconds since boot, nil for this event's own.
    /// - Returns: The addressed event, or nil when this is no key event or AppKit makes none.
    @MainActor public func keyEvent(addressedTo window: NSWindow, at timestamp: TimeInterval? = nil) -> NSEvent? {
        guard [.keyDown, .keyUp, .flagsChanged].contains(type) else { return nil }
        // A flags-changed event has no characters and no repeat flag (asking raises).
        let typed = type != .flagsChanged
        return NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifierFlags, timestamp: timestamp ?? self.timestamp,
                                windowNumber: window.windowNumber, context: nil, characters: typed ? characters ?? "" : "",
                                charactersIgnoringModifiers: typed ? charactersIgnoringModifiers ?? "" : "",
                                isARepeat: typed && isARepeat, keyCode: keyCode)
    }

    /// Posts the key event `cgEvent` carries to this app's event queue, addressed to `window` when there is one
    /// (``keyEvent(addressedTo:at:)``), else as it is, for the key window. Never posts to another process.
    ///
    /// An addressed event's time is `cgEvent`'s own ticks at `ticksPerSecond`, the intended press time the
    /// sequence stamped it with: where a fresh event carries no timestamp (macOS 27) the sequence's ticks are
    /// the host clock's, which AppKit does not read as seconds since boot (cmux28, 2026-11-30: every addressed
    /// press ran 17.7 h "late", so the burst bench matched no press to what it did).
    ///
    /// - Parameters:
    ///   - cgEvent: The key event to post.
    ///   - window: The window the key is for, nil for the key window.
    ///   - ticksPerSecond: The rate of `cgEvent.timestamp`'s ticks (`DebugKeySequence.Stamp`).
    @MainActor public static func postKey(_ cgEvent: CGEvent, addressedTo window: NSWindow?, ticksPerSecond: Double) {
        guard let event = NSEvent(cgEvent: cgEvent) else { return }
        let pressed = ticksPerSecond > 0 ? Double(cgEvent.timestamp) / ticksPerSecond : event.timestamp
        NSApp.postEvent(window.flatMap { event.keyEvent(addressedTo: $0, at: pressed) } ?? event, atStart: false)
    }
}
#endif
