import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserPointerAndDevToolsQuirksTests {
    private static func mouse(_ type: NSEvent.EventType, at point: CGPoint, in window: NSWindow,
                              modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers,
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil,
                                        eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private static func key(_ keyCode: UInt16, chars: String, in window: NSWindow,
                            modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: window.windowNumber, context: nil,
                                      characters: chars, charactersIgnoringModifiers: chars,
                                      isARepeat: false, keyCode: keyCode))
    }

    @Test func devToolsDividerControlClickAndDragCancellation() throws {
        _ = NSApplication.shared
        let divider = CEFDevToolsDivider(frame: NSRect(x: 100, y: 0, width: 10, height: 300))
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        let child = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        let other = NSWindow(contentRect: NSRect(x: 500, y: 0, width: 200, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        child.isReleasedWhenClosed = false
        other.isReleasedWhenClosed = false
        defer { parent.removeChildWindow(child); child.close(); other.close(); parent.close() }
        parent.contentView?.addSubview(divider)
        parent.addChildWindow(child, ordered: .above)

        let pt = divider.convert(CGPoint(x: 5, y: 150), to: nil)

        // Control-click delegates to context menu instead of starting a drag.
        divider.mouseDown(with: try Self.mouse(.leftMouseDown, at: pt, in: parent, modifiers: [.control]))
        #expect(!divider.dragging)

        // Escape cancels drag.
        divider.mouseDown(with: try Self.mouse(.leftMouseDown, at: pt, in: parent))
        #expect(divider.dragging)
        divider.cancelOperation(nil)
        #expect(!divider.dragging)

        // Child window resigning key cancels drag.
        divider.mouseDown(with: try Self.mouse(.leftMouseDown, at: pt, in: parent))
        #expect(divider.dragging)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: child)
        #expect(!divider.dragging)

        // Another window becoming key cancels drag.
        divider.mouseDown(with: try Self.mouse(.leftMouseDown, at: pt, in: parent))
        #expect(divider.dragging)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: other)
        #expect(!divider.dragging)

        // Detaching an ancestor container removes the divider from its window and cancels drag.
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        parent.contentView?.addSubview(container)
        divider.removeFromSuperview()
        container.addSubview(divider)
        divider.mouseDown(with: try Self.mouse(.leftMouseDown, at: pt, in: parent))
        #expect(divider.dragging)
        container.removeFromSuperview()
        #expect(!divider.dragging)
    }

    @Test func extensionActionButtonControlClickOpensMenuInsteadOfRunning() throws {
        _ = NSApplication.shared
        let button = ExtensionActionButton(actionID: "ext.demo")
        button.frame = NSRect(x: 0, y: 0, width: 28, height: 28)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(button)

        var runs = 0, menus = 0
        button.onRun = { runs += 1 }
        button.onMenu = { _ in menus += 1 }

        let pt = button.convert(CGPoint(x: 14, y: 14), to: nil)
        button.mouseDown(with: try Self.mouse(.leftMouseDown, at: pt, in: window, modifiers: [.control]))
        #expect(menus == 1)
        #expect(runs == 0)
    }

    @Test func pageInfoChipIgnoresControlClickAndModifiedKeys() throws {
        _ = NSApplication.shared
        let chip = PageInfoChipButton(frame: NSRect(x: 0, y: 0, width: 32, height: 24))
        chip.indicator = PageInfoIndicator(symbol: "lock", isTriggerable: true)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(chip)

        var presses = 0
        chip.onPress = { presses += 1 }

        let pt = chip.convert(CGPoint(x: 16, y: 12), to: nil)
        chip.mouseDown(with: try Self.mouse(.leftMouseDown, at: pt, in: window, modifiers: [.control]))
        chip.mouseUp(with: try Self.mouse(.leftMouseUp, at: pt, in: window, modifiers: [.control]))
        #expect(presses == 0)

        chip.keyDown(with: try Self.key(36, chars: "\r", in: window, modifiers: [.command]))
        chip.keyDown(with: try Self.key(49, chars: " ", in: window, modifiers: [.option]))
        #expect(presses == 0, "modified Return/Space must not activate the page info chip")

        chip.keyDown(with: try Self.key(36, chars: "\r", in: window))
        #expect(presses == 1)
    }
}
