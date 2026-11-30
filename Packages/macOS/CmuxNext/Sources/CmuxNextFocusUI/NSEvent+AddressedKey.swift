#if DEBUG || CMUX_BENCH_HOOKS
public import AppKit

extension NSEvent {
    /// This key event (key-down, key-up or flags-changed) as the same key in `window`: same time, key code,
    /// modifiers, characters and repeat flag, and `window` as its window.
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

    /// Posts the key event `cgEvent` carries to this app's event queue, addressed to `window` when there is one
    /// (``keyEvent(addressedTo:)``), else as it is, for the key window. Never posts to another process.
    ///
    /// - Parameters:
    ///   - cgEvent: The key event to post.
    ///   - window: The window the key is for, nil for the key window.
    @MainActor public static func postKey(_ cgEvent: CGEvent, addressedTo window: NSWindow?) {
        guard let event = NSEvent(cgEvent: cgEvent) else { return }
        NSApp.postEvent(window.flatMap(event.keyEvent(addressedTo:)) ?? event, atStart: false)
    }
}
#endif
