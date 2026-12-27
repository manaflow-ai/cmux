import AppKit
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// Control-click on sidebar section headers, item rows, and card buttons opens context menus instead of
/// activating/toggling, and releasing outside a section header does not toggle it.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarControlClickTests {
    private static func mouse(_ type: NSEvent.EventType, at point: CGPoint, in window: NSWindow,
                              modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers,
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil,
                                        eventNumber: 0, clickCount: 1, pressure: 1))
    }

    @Test func sectionHeaderControlClickOpensMenuAndOutOfBoundsReleaseDoesNotToggle() throws {
        _ = NSApplication.shared
        let header = SidebarSectionHeaderView(frame: NSRect(x: 0, y: 0, width: 220, height: 28))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(header)
        header.layoutSubtreeIfNeeded()

        var presses = 0, menus = 0
        header.onPress = { presses += 1 }
        header.onContextMenu = { _, _ in menus += 1 }

        let inside = header.convert(CGPoint(x: 20, y: 14), to: nil)
        let outside = header.convert(CGPoint(x: 20, y: 80), to: nil)

        header.mouseDown(with: try Self.mouse(.leftMouseDown, at: inside, in: window, modifiers: [.control]))
        header.mouseUp(with: try Self.mouse(.leftMouseUp, at: inside, in: window, modifiers: [.control]))
        #expect(menus == 1)
        #expect(presses == 0)

        header.mouseDown(with: try Self.mouse(.leftMouseDown, at: inside, in: window))
        header.mouseUp(with: try Self.mouse(.leftMouseUp, at: outside, in: window))
        #expect(presses == 0, "releasing outside section header must not toggle collapse")

        header.mouseDown(with: try Self.mouse(.leftMouseDown, at: inside, in: window))
        header.mouseUp(with: try Self.mouse(.leftMouseUp, at: inside, in: window))
        #expect(presses == 1)
    }

    @Test func cardTextButtonControlClickDoesNotPress() throws {
        _ = NSApplication.shared
        let button = SidebarCardTextButton(frame: NSRect(x: 0, y: 0, width: 80, height: 24))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(button)
        button.layoutSubtreeIfNeeded()

        var presses = 0
        button.onPress = { presses += 1 }

        let inside = button.convert(CGPoint(x: 40, y: 12), to: nil)
        button.mouseDown(with: try Self.mouse(.leftMouseDown, at: inside, in: window, modifiers: [.control]))
        button.mouseUp(with: try Self.mouse(.leftMouseUp, at: inside, in: window, modifiers: [.control]))
        #expect(presses == 0, "Control-click on card button must delegate to menu(for:) rather than firing onPress")
    }

    @Test func itemRowControlClickOpensContextMenuInsteadOfActivating() throws {
        _ = NSApplication.shared
        let row = SidebarItemRowView(frame: NSRect(x: 0, y: 0, width: 220, height: 32))
        row.activatesOnPress = true
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(row)
        row.layoutSubtreeIfNeeded()

        var activations = 0, menus = 0
        row.onPress = { activations += 1 }
        row.onContextMenu = { _, _ in menus += 1 }

        let inside = row.convert(CGPoint(x: row.pill.frame.midX, y: row.pill.frame.midY), to: nil)
        row.mouseDown(with: try Self.mouse(.leftMouseDown, at: inside, in: window, modifiers: [.control]))
        row.mouseUp(with: try Self.mouse(.leftMouseUp, at: inside, in: window, modifiers: [.control]))
        #expect(menus == 1)
        #expect(activations == 0)
    }
}
