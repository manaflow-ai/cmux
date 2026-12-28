#if DEBUG
import AppKit
@testable import CmuxNextCloudUI
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct EnvClickAreaPointerTests {
    private static func mouse(_ type: NSEvent.EventType, at point: CGPoint, in window: NSWindow,
                              modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers,
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil,
                                        eventNumber: 0, clickCount: 1, pressure: 1))
    }

    @Test func envClickAreaRequiresActivePressAndIgnoresControlClickAndDetach() throws {
        _ = NSApplication.shared
        var presses = 0
        let area = EnvClickArea(NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 28))) { presses += 1 }
        area.translatesAutoresizingMaskIntoConstraints = true
        area.frame = NSRect(x: 20, y: 20, width: 120, height: 28)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(area)

        let inside = area.convert(CGPoint(x: 60, y: 14), to: nil)
        area.mouseDown(with: try Self.mouse(.leftMouseDown, at: inside, in: window, modifiers: [.control]))
        area.mouseUp(with: try Self.mouse(.leftMouseUp, at: inside, in: window, modifiers: [.control]))
        #expect(presses == 0)

        area.mouseUp(with: try Self.mouse(.leftMouseUp, at: inside, in: window))
        #expect(presses == 0)

        area.mouseDown(with: try Self.mouse(.leftMouseDown, at: inside, in: window))
        area.removeFromSuperview()
        window.contentView?.addSubview(area)
        area.mouseUp(with: try Self.mouse(.leftMouseUp, at: inside, in: window))
        #expect(presses == 0)

        area.mouseDown(with: try Self.mouse(.leftMouseDown, at: inside, in: window))
        area.mouseUp(with: try Self.mouse(.leftMouseUp, at: inside, in: window))
        #expect(presses == 1)
    }
}
#endif
