import AppKit
@testable import CmuxNextApp
import Testing

/// `debug.mouse` drives multi-clicks as real ones arrive: a press and a release per click, each carrying its click
/// count, so a view's triple-click path (a paragraph's selection) can be driven from the socket (the verifier on
/// 558bb23 could not: the hook had no click count 3).
@MainActor @Suite
struct DebugMouseClickCountTests {
    @Test func aTripleClickIsThreePressesCountingUpToThree() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let events = DebugMouse.presses(3, down: .leftMouseDown, up: .leftMouseUp, at: NSPoint(x: 20, y: 30), in: window,
                                        flags: [])
        let posted = events.compactMap { $0 }
        #expect(posted.count == 6)
        #expect(posted.map(\.type) == [.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp])
        #expect(posted.map(\.clickCount) == [1, 1, 2, 2, 3, 3])
        // Top-left window points in, the window's own bottom-left base points out: one spot for every press.
        let height = window.contentView?.bounds.height ?? window.frame.height
        #expect(posted.allSatisfy { $0.locationInWindow == NSPoint(x: 20, y: height - 30) })
    }
}
