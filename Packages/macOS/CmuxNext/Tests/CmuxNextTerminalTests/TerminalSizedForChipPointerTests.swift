import AppKit
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct TerminalSizedForChipPointerTests {
    private static func mouse(_ type: NSEvent.EventType, at point: CGPoint, in window: NSWindow,
                              modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers,
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil,
                                        eventNumber: 0, clickCount: 1, pressure: 1))
    }

    @Test func chipRequiresActivePressAndIgnoresControlClickAndWindowDetach() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 460, height: 120), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 120))
        window.contentView = root
        let chip = TerminalSizedForChip()
        root.addSubview(chip)
        chip.show(TerminalSizedFor(deviceName: "iPhone", deviceKind: "iphone", sameDevice: false,
                                   grid: TerminalGridSize(columns: 54, rows: 44), symbol: "iphone"))
        chip.frame = CGRect(origin: CGPoint(x: 20, y: 20), size: chip.fittingSize)
        chip.layoutSubtreeIfNeeded()

        var opens = 0
        chip.onOpen = { opens += 1 }
        let inside = chip.convert(CGPoint(x: chip.bounds.midX, y: chip.bounds.midY), to: nil)

        // Control-click does not open.
        chip.mouseDown(with: try Self.mouse(.leftMouseDown, at: inside, in: window, modifiers: [.control]))
        chip.mouseUp(with: try Self.mouse(.leftMouseUp, at: inside, in: window, modifiers: [.control]))
        #expect(opens == 0)

        // Stray mouseUp without prior active press does not open.
        chip.mouseUp(with: try Self.mouse(.leftMouseUp, at: inside, in: window))
        #expect(opens == 0)

        // Detaching from window mid-press clears press state.
        chip.mouseDown(with: try Self.mouse(.leftMouseDown, at: inside, in: window))
        chip.removeFromSuperview()
        root.addSubview(chip)
        chip.mouseUp(with: try Self.mouse(.leftMouseUp, at: inside, in: window))
        #expect(opens == 0)

        // Plain press + release inside opens once.
        chip.mouseDown(with: try Self.mouse(.leftMouseDown, at: inside, in: window))
        chip.mouseUp(with: try Self.mouse(.leftMouseUp, at: inside, in: window))
        #expect(opens == 1)
    }
}
