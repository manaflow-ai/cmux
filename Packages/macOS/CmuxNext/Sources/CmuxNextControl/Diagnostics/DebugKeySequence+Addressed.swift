#if DEBUG || CMUX_BENCH_HOOKS
public import AppKit

extension NSEvent {
    /// This key event (key-down, key-up or flags-changed) as the same key in `window`: same key code,
    /// modifiers, characters, repeat flag and time, with `window` as its window.
    ///
    /// A key event made from a `CGEvent` names no window: AppKit gives it to the key window, and an app that
    /// was never activated has none on macOS 27. `debug.key {"sequence", "address_when_inactive": true}` posts
    /// each of its events addressed like this, so the app's dispatch (`keyWindow ?? event.window`) routes it
    /// to the window the call named.
    ///
    /// - Parameter window: The window the key is for.
    /// - Returns: The addressed event, or nil when this is no key event or AppKit makes none.
    @MainActor public func keyEvent(addressedTo window: NSWindow) -> NSEvent? {
        guard [.keyDown, .keyUp, .flagsChanged].contains(type) else { return nil }
        // A flags-changed event has no characters and no repeat flag (asking raises).
        let typed = type != .flagsChanged
        return NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifierFlags, timestamp: timestamp,
                                windowNumber: window.windowNumber, context: nil, characters: typed ? characters ?? "" : "",
                                charactersIgnoringModifiers: typed ? charactersIgnoringModifiers ?? "" : "",
                                isARepeat: typed && isARepeat, keyCode: keyCode)
    }
}

extension DebugKeySequence.Stamp {
    /// The event to post for `cgEvent`, one of this sequence's: at its intended press time (``retimed(_:from:)``)
    /// and, with a `window`, addressed to it (`NSEvent.keyEvent(addressedTo:)`), so an addressed press's input
    /// age is measured from the same clock as a key-window one's.
    ///
    /// - Parameters:
    ///   - cgEvent: The step's event, stamped by ``timestamp(at:)``.
    ///   - window: The window the key is for, nil for the key window.
    /// - Returns: The event, or nil when AppKit makes none from `cgEvent`.
    @MainActor public func keyEvent(from cgEvent: CGEvent, addressedTo window: NSWindow?) -> NSEvent? {
        guard let event = NSEvent(cgEvent: cgEvent) else { return nil }
        let timed = retimed(event, from: cgEvent)
        return window.flatMap(timed.keyEvent(addressedTo:)) ?? timed
    }
}

extension DebugKeySequence.Delivery {
    /// How a sequence's events reach `window`, asked after the call tried to make it key without activating
    /// the app: `NSApp.keyWindow` can stay nil on macOS 27 while the window's own flag is set, so either counts.
    ///
    /// - Parameters:
    ///   - window: The window the call named.
    ///   - addressWhenInactive: The call's `address_when_inactive`.
    @MainActor public init?(of window: NSWindow, addressWhenInactive: Bool) {
        self.init(becameKey: NSApp.keyWindow === window || window.isKeyWindow, appActive: NSApp.isActive,
                  addressWhenInactive: addressWhenInactive)
    }
}
#endif
