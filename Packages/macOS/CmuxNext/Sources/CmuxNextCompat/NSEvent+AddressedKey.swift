#if canImport(AppKit)
public import AppKit

extension NSEvent {
    /// This key down or up rebuilt with `window`'s number, as AppKit delivers a key to it; any other event, or no
    /// window, as it is. An event made from a `CGEvent` has no window, and on macOS 27 a never-activated app has no key
    /// window either, so `debug.key` addresses a bench's keys to the window it wanted key (the app's dispatch acts in
    /// `keyWindow ?? event.window`).
    @MainActor public func addressed(to window: NSWindow?) -> NSEvent {
        guard let window, type == .keyDown || type == .keyUp else { return self }
        return NSEvent.keyEvent(with: type, location: locationInWindow, modifierFlags: modifierFlags, timestamp: timestamp,
                                windowNumber: window.windowNumber, context: nil, characters: characters ?? "",
                                charactersIgnoringModifiers: charactersIgnoringModifiers ?? "", isARepeat: isARepeat,
                                keyCode: keyCode) ?? self
    }
}
#endif
