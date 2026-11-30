#if DEBUG
import AppKit
import CmuxNextFocusUI
import CmuxNextTestSupport
import Testing

/// `NSEvent.keyEvent(addressedTo:)`: what `debug.key {"sequence", "address_when_inactive": true}` posts when the
/// app has no key window (a never-activated app on macOS 27: every burst bench sequence was refused, so the perf
/// cron's `tab_close.*` rows never measured, cmux#24569). The key stays the same key and names the window.
@MainActor @Suite(.serialized, .closesItsWindows)
struct AddressedKeyEventTests {
    private static func window() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 80), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    /// Cmd-W as a sequence makes it: a `CGEvent` with its intended press time, which names no window.
    private static func commandW(down: Bool, repeats: Bool = false) throws -> NSEvent {
        let made = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 13, keyDown: down))
        made.flags = .maskCommand
        if repeats { made.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        return try #require(NSEvent(cgEvent: made))
    }

    @Test func aKeyDownKeepsItsKeyAndNamesTheWindow() throws {
        let window = Self.window()
        defer { window.close() }
        let event = try Self.commandW(down: true, repeats: true)
        #expect(event.windowNumber != window.windowNumber, "the made event names no window")
        let addressed = try #require(event.keyEvent(addressedTo: window))
        #expect(addressed.windowNumber == window.windowNumber)
        #expect(addressed.type == .keyDown && addressed.keyCode == 13 && addressed.isARepeat)
        #expect(addressed.modifierFlags.contains(.command))
        #expect(addressed.timestamp == event.timestamp, "the intended press time the bench times the press by")
        #expect(addressed.charactersIgnoringModifiers == event.charactersIgnoringModifiers)
        // The sequence's intended press time, where AppKit does not read the event's ticks as seconds (macOS 27).
        #expect(event.keyEvent(addressedTo: window, at: 1234.5)?.timestamp == 1234.5)
    }

    @Test func aKeyUpAndAModifierChangeAreAddressedAndOtherEventsAreNot() throws {
        let window = Self.window()
        defer { window.close() }
        let up = try #require(try Self.commandW(down: false).keyEvent(addressedTo: window))
        #expect(up.type == .keyUp && up.windowNumber == window.windowNumber && !up.isARepeat)
        let command = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 55, keyDown: true))
        command.type = .flagsChanged
        command.flags = .maskCommand
        let modifier = try #require(NSEvent(cgEvent: command))
        let flags = try #require(modifier.keyEvent(addressedTo: window))
        #expect(flags.type == .flagsChanged && flags.keyCode == 55 && flags.windowNumber == window.windowNumber)
        #expect(flags.modifierFlags.contains(.command))
        let move = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: 0,
                                                   context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        #expect(move.keyEvent(addressedTo: window) == nil)
    }
}
#endif
