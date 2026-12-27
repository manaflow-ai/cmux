import AppKit
import CmuxNextDesign
@testable import CmuxNextLayout
import CmuxNextTestSupport
import Testing

/// Split divider and floating Chief panel drags cancel cleanly on focus loss / Escape, and Control-click
/// on a floating Chief panel does not start a drag.
@MainActor @Suite(.serialized, .closesItsWindows) struct DividerAndChiefDragCancelTests {
    private static func mouse(_ type: NSEvent.EventType, at point: CGPoint, in window: NSWindow,
                              modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers,
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil,
                                        eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private static func escapeKey(in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: window.windowNumber, context: nil,
                                      characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                      isARepeat: false, keyCode: 53))
    }

    @Test func dividerDragCancelsOnAppResignActive() throws {
        _ = NSApplication.shared
        let handle = DividerHandleView(kind: .split(SplitID("s1")), axis: .horizontal)
        handle.frame = NSRect(x: 100, y: 0, width: 10, height: 400)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(handle)

        var cancelled = false
        handle.onDrag = { event in
            if case .cancelled = event { cancelled = true }
        }

        let pt = handle.convert(CGPoint(x: 5, y: 200), to: nil)
        handle.mouseDown(with: try Self.mouse(.leftMouseDown, at: pt, in: window))
        #expect(handle.isDragging)

        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
        #expect(!handle.isDragging)
        #expect(cancelled)
    }

    @Test func chiefPanelDragCancelsOnEscapeAndFocusLossAndIgnoresControlClick() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = try #require(window.contentView)

        var hides = 0, moves = 0
        let panel = ChiefPanelView(title: "Chief", actions: .init(toggleDock: {}, hide: { hides += 1 }, moved: { _ in moves += 1 }))
        let startFrame = NSRect(x: 200, y: 120, width: 320, height: 400)
        panel.frame = startFrame
        panel.mount(in: host)
        panel.setFloating(true)
        panel.frame = startFrame

        // 1. Escape during drag restores frame without hiding the panel or committing a move.
        let down = CGPoint(x: startFrame.midX, y: startFrame.maxY - 12)
        let dragged = CGPoint(x: down.x + 80, y: down.y - 40)
        panel.mouseDown(with: try Self.mouse(.leftMouseDown, at: down, in: window))
        panel.mouseDragged(with: try Self.mouse(.leftMouseDragged, at: dragged, in: window))
        #expect(panel.frame != startFrame)
        #expect(panel.performKeyEquivalent(with: try Self.escapeKey(in: window)))
        #expect(panel.frame == startFrame)
        #expect(hides == 0, "Escape during drag must cancel the drag instead of hiding Chief")
        panel.mouseUp(with: try Self.mouse(.leftMouseUp, at: dragged, in: window))
        #expect(moves == 0)

        // 2. App resign active during drag restores frame and prevents commit on late mouseUp.
        panel.mouseDown(with: try Self.mouse(.leftMouseDown, at: down, in: window))
        panel.mouseDragged(with: try Self.mouse(.leftMouseDragged, at: dragged, in: window))
        #expect(panel.frame != startFrame)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
        #expect(panel.frame == startFrame)
        panel.mouseUp(with: try Self.mouse(.leftMouseUp, at: dragged, in: window))
        #expect(moves == 0)

        // 3. Control-click does not start a drag.
        panel.mouseDown(with: try Self.mouse(.leftMouseDown, at: down, in: window, modifiers: [.control]))
        panel.mouseDragged(with: try Self.mouse(.leftMouseDragged, at: dragged, in: window, modifiers: [.control]))
        panel.mouseUp(with: try Self.mouse(.leftMouseUp, at: dragged, in: window, modifiers: [.control]))
        #expect(panel.frame == startFrame)
        #expect(moves == 0)
    }

    @Test func dividerDragCancelsWhenChildWindowResignsKeyOrOtherWindowBecomesKey() throws {
        _ = NSApplication.shared
        let handle = DividerHandleView(kind: .split(SplitID("s2")), axis: .horizontal)
        handle.frame = NSRect(x: 100, y: 0, width: 10, height: 400)
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        let child = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        let other = NSWindow(contentRect: NSRect(x: 500, y: 0, width: 200, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        child.isReleasedWhenClosed = false
        other.isReleasedWhenClosed = false
        defer { parent.removeChildWindow(child); child.close(); other.close(); parent.close() }
        parent.contentView?.addSubview(handle)
        parent.addChildWindow(child, ordered: .above)

        var cancels = 0
        handle.onDrag = { if case .cancelled = $0 { cancels += 1 } }
        let pt = handle.convert(CGPoint(x: 5, y: 200), to: nil)

        // Chromium child window resigns key mid-drag.
        handle.mouseDown(with: try Self.mouse(.leftMouseDown, at: pt, in: parent))
        #expect(handle.isDragging)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: child)
        #expect(!handle.isDragging)
        #expect(cancels == 1)

        // Another cmux window becomes key mid-drag.
        handle.mouseDown(with: try Self.mouse(.leftMouseDown, at: pt, in: parent))
        #expect(handle.isDragging)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: other)
        #expect(!handle.isDragging)
        #expect(cancels == 2)
    }

    @Test func chiefLauncherPanelDragCancelsOnEscapeWithoutDismissingOrSaving() throws {
        _ = NSApplication.shared
        let suite = "ChiefLauncherDragCancelTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let frames = FloatingChatFrames(defaults: defaults, storageKey: "frames")
        let launcher = ChiefLauncherPanel(frames: frames)
        defer { launcher.close() }

        var dismissed = 0
        launcher.onDismiss = { dismissed += 1 }
        let startOrigin = NSPoint(x: 240, y: 240)
        launcher.setFrame(NSRect(origin: startOrigin, size: CGSize(width: 400, height: 300)), display: false)
        launcher.orderFrontRegardless()

        let down = CGPoint(x: 200, y: 150)
        let dragged = CGPoint(x: 260, y: 120)
        launcher.sendEvent(try Self.mouse(.leftMouseDown, at: down, in: launcher))
        launcher.sendEvent(try Self.mouse(.leftMouseDragged, at: dragged, in: launcher))
        #expect(launcher.frame.origin != startOrigin)

        launcher.sendEvent(try Self.escapeKey(in: launcher))
        #expect(launcher.frame.origin == startOrigin)
        #expect(dismissed == 0, "Escape during launcher drag must restore frame instead of dismissing")

        // Late mouseUp must not save or move after cancellation.
        launcher.sendEvent(try Self.mouse(.leftMouseUp, at: dragged, in: launcher))
        #expect(launcher.frame.origin == startOrigin)
        if let screen = launcher.screen {
            #expect(frames.frame(onDisplay: FloatingChatFrames.display(screen)) == nil,
                    "cancelled drag must not persist its intermediate frame")
        }
    }
}
