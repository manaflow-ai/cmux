#if canImport(AppKit)
public import AppKit

extension NSEvent {
    /// This key down or up rebuilt with `window`'s number, as AppKit delivers a key to it; any other event, or no
    /// window, as it is. An event made from a `CGEvent` has no window, and on macOS 27 a never-activated app has no key
    /// window either, so `debug.key` addresses a bench's keys to the window it wanted key (the app's dispatch acts in
    /// `keyWindow ?? event.window`).
    ///
    /// The rebuilt event keeps this event's own `CGEvent` timestamp: `keyEvent(with:)`'s seconds land on another clock
    /// base (a bench saw every input age off by about a day, the time the host had slept), and the bench matches each
    /// press to what it did by that time. When the round trip through `CGEvent` loses the window, the rebuilt one stands.
    @MainActor public func addressed(to window: NSWindow?) -> NSEvent {
        guard let window, type == .keyDown || type == .keyUp else { return self }
        guard let rebuilt = NSEvent.keyEvent(with: type, location: locationInWindow, modifierFlags: modifierFlags,
                                             timestamp: timestamp, windowNumber: window.windowNumber, context: nil,
                                             characters: characters ?? "", charactersIgnoringModifiers: charactersIgnoringModifiers ?? "",
                                             isARepeat: isARepeat, keyCode: keyCode) else { return self }
        guard let ticks = cgEvent?.timestamp, let rebuiltCG = rebuilt.cgEvent, rebuiltCG.timestamp != ticks else { return rebuilt }
        rebuiltCG.timestamp = ticks
        guard let stamped = NSEvent(cgEvent: rebuiltCG), stamped.windowNumber == window.windowNumber else { return rebuilt }
        return stamped
    }
}
#endif
