import AppKit
import CmuxRemoteLayerWire
import Testing
@testable import CmuxRemoteLayerKit

// These make borderless windows; the one ordered in is the helper's own, which is never seen (alpha 0, no clicks, never key).

@Suite("Scrolling in a helper")
@MainActor
struct RemoteLayerScrollTests {
    static func scroll(dy: Double, phase: NSEvent.Phase = [], momentum: NSEvent.Phase = [], precise: Bool = true,
                       x: Double = 100, y: Double = 150) -> RemoteLayerMessage.Scroll {
        .init(seq: 1, x: x, y: y, dx: 0, dy: dy, precise: precise, phase: phase.rawValue, momentum: momentum.rawValue, modifiers: 0)
    }

    @Test("scroll views in a helper scroll on the main thread, event by event")
    func mainThreadScrolling() {
        RemoteLayerScrolling.useMainThreadScrolling()
        // Responsive scrolling reads a gesture's events from the window server, which never sends the helper's window
        // any: with it, a trackpad gesture scrolled once and stopped.
        #expect(!NSScrollView.isCompatibleWithResponsiveScrolling)
        final class Inheriting: NSScrollView {}
        #expect(!Inheriting.isCompatibleWithResponsiveScrolling)  // subclasses that do not override it inherit it
    }

    @Test("a trackpad scroll is a real scroll event, in the helper's window at its point")
    func realEvent() throws {
        let window = NSWindow(contentRect: NSRect(x: 300, y: 200, width: 200, height: 100), styleMask: [.borderless],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let point = NSPoint(x: 30, y: 80)
        let event = try #require(RemoteLayerInput.scrollEvent(Self.scroll(dy: -12, phase: .changed), at: point, in: window))
        #expect(event.cgEvent != nil)
        #expect(event.type == .scrollWheel)
        // The window goes in by key-value coding only when that cannot raise; on this macOS it can go in.
        #expect(RemoteLayerInput.eventWindowIsSettable)
        #expect(event.window === window)
        #expect(event.locationInWindow == point)
        #expect(event.phase == .changed)
        #expect(event.momentumPhase == [])
        #expect(event.hasPreciseScrollingDeltas)
        #expect(event.scrollingDeltaY < 0)
        // AppKit's gesture scrolling reads this; on a subclass that overrode only the public properties it raised
        // "Invalid message sent to event NullEvent" and aborted the helper (2026-12-11).
        let delta = try #require(event.value(forKey: "_unacceleratedScrollingDeltaY") as? Double)
        #expect(delta < 0)
    }

    @Test("a mouse wheel is a line scroll with no phase")
    func wheel() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 50, height: 50), styleMask: [.borderless],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let event = try #require(RemoteLayerInput.scrollEvent(Self.scroll(dy: 3, precise: false), at: NSPoint(x: 5, y: 5), in: window))
        #expect(!event.hasPreciseScrollingDeltas)
        #expect(event.phase == [])
        #expect(event.scrollingDeltaY > 0)
    }

    @Test("a trackpad gesture over a text view scrolls it all the way, not one step")
    func gestureOverATextView() throws {
        // The helper's window sits where the pane is on screen once cmux says hello; a window on no screen does not
        // scroll at all, so this needs one.
        guard let screen = NSScreen.screens.first else { return }
        let window = RemoteLayerWindow(size: NSSize(width: 300, height: 300))
        window.setFrameOrigin(NSPoint(x: screen.frame.minX + 40, y: screen.frame.minY + 40))
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        content.wantsLayer = true
        let scrollView = NSScrollView(frame: NSRect(x: 20, y: 20, width: 200, height: 200))
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        text.isVerticallyResizable = true
        text.string = (1...300).map { "line \($0)" }.joined(separator: "\n")
        scrollView.documentView = text
        content.addSubview(scrollView)
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        text.scroll(NSPoint(x: 0, y: 1000))
        let start = scrollView.contentView.bounds.origin.y
        // As in the helper: its window is in the window list (alpha 0, never key, takes no clicks), and each scroll comes
        // on a turn of its own, about a frame apart.
        window.orderFrontRegardless()
        let input = RemoteLayerInput(window: window)
        let steps = [Self.scroll(dy: 0, phase: .mayBegin), Self.scroll(dy: -10, phase: .began)]
            + Array(repeating: Self.scroll(dy: -10, phase: .changed), count: 8) + [Self.scroll(dy: 0, phase: .ended)]
        for step in steps {
            input.scroll(step)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.016))
        }
        let moved = scrollView.contentView.bounds.origin.y - start
        // Every step: a gesture taken over by responsive scrolling stopped after its first 10 points. Only a process in
        // a login session has a window server window (a number) to scroll; over ssh nothing scrolls at all.
        if window.windowNumber > 0, window.screen != nil { #expect(moved >= 80, "moved \(moved)") }
        window.close()
    }
}
