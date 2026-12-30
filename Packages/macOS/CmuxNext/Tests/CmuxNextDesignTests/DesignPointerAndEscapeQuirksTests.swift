import AppKit
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct DesignPointerAndEscapeQuirksTests {
    private static func mouse(_ type: NSEvent.EventType, at point: CGPoint, in window: NSWindow,
                              modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers,
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil,
                                        eventNumber: 0, clickCount: 1, pressure: 1))
    }

    @Test func glassMenuStepperButtonRequiresActivePressAndIgnoresControlClick() throws {
        _ = NSApplication.shared
        let button = GlassMenuStepperButton(symbol: "minus", label: "Zoom Out")
        button.frame = NSRect(x: 0, y: 0, width: 40, height: 28)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(button)

        var presses = 0
        button.onPress = { presses += 1 }
        let inside = button.convert(CGPoint(x: 20, y: 14), to: nil)

        // Control-click does not press.
        button.mouseDown(with: try Self.mouse(.leftMouseDown, at: inside, in: window, modifiers: [.control]))
        button.mouseUp(with: try Self.mouse(.leftMouseUp, at: inside, in: window, modifiers: [.control]))
        #expect(presses == 0)

        // Stray mouseUp without prior active mouseDown (or after mouseExited) does not press.
        button.mouseUp(with: try Self.mouse(.leftMouseUp, at: inside, in: window))
        #expect(presses == 0)

        button.mouseDown(with: try Self.mouse(.leftMouseDown, at: inside, in: window))
        button.mouseExited(with: try Self.mouse(.mouseMoved, at: inside, in: window))
        button.mouseUp(with: try Self.mouse(.leftMouseUp, at: inside, in: window))
        #expect(presses == 0)

        // Press followed by window detach clears press state.
        button.mouseDown(with: try Self.mouse(.leftMouseDown, at: inside, in: window))
        button.removeFromSuperview()
        window.contentView?.addSubview(button)
        button.mouseUp(with: try Self.mouse(.leftMouseUp, at: inside, in: window))
        #expect(presses == 0)

        // Plain press + release inside fires once.
        button.mouseDown(with: try Self.mouse(.leftMouseDown, at: inside, in: window))
        button.mouseUp(with: try Self.mouse(.leftMouseUp, at: inside, in: window))
        #expect(presses == 1)
    }

    @Test func titlebarBandButtonLongPressCancelsWhenReleasedOutsideBounds() throws {
        _ = NSApplication.shared
        final class Receiver: NSObject {
            var clicks = 0
            @objc func act(_ sender: Any?) { clicks += 1 }
        }
        let receiver = Receiver()
        let button = TitlebarBandButton(symbol: "chevron.left")
        button.frame = NSRect(x: 20, y: 20, width: 32, height: 28)
        button.target = receiver
        button.action = #selector(Receiver.act(_:))
        button.longPressOpensMenu = true
        button.menuProvider = { NSMenu() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(button)

        let inside = button.convert(CGPoint(x: 16, y: 14), to: nil)
        let outside = button.convert(CGPoint(x: 140, y: 14), to: nil)

        // Post a queued leftMouseUp outside bounds before calling mouseDown so the tracking loop consumes it immediately.
        let upOutside = try Self.mouse(.leftMouseUp, at: outside, in: window)
        NSApp.postEvent(upOutside, atStart: true)
        button.mouseDown(with: try Self.mouse(.leftMouseDown, at: inside, in: window))
        #expect(receiver.clicks == 0, "releasing outside TitlebarBandButton must cancel the click")

        // Releasing inside bounds fires the action.
        let upInside = try Self.mouse(.leftMouseUp, at: inside, in: window)
        NSApp.postEvent(upInside, atStart: true)
        button.mouseDown(with: try Self.mouse(.leftMouseDown, at: inside, in: window))
        #expect(receiver.clicks == 1)
    }
}
