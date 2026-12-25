#if canImport(AppKit)
import AppKit
@testable import CmuxNextCompat
import CmuxNextTestSupport
import Testing

/// The debug and perf verbs that synthesize a scroll (`debug.sidebar_wheel`, `debug.mouse {scroll}`,
/// `perf.drive.scroll`) made it from a `CGEvent` and handed it to the view under the point, or to the window. Both
/// skip the application's `sendEvent`: no local event monitor saw a bench's scroll, so whatever the app does or holds
/// back while a person scrolls did not happen in the run a bench timed, and the view read a screen point as the
/// event's place in its window. ``SyntheticInput/send(_:addressedTo:)`` is the one way in they share now.
@MainActor @Suite(.serialized, .closesItsWindows)
struct SyntheticInputSendTests {
    private final class Recorder: NSView {
        var scrolls: [NSPoint] = []
        override func scrollWheel(with event: NSEvent) { scrolls.append(convert(event.locationInWindow, from: nil)) }
    }

    /// A window ordered in behind every other: on a host with a screen the application hands it its events.
    private static func window() -> (NSWindow, Recorder) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 240, y: 180, width: 300, height: 200), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = Recorder(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        window.contentView = view
        window.orderBack(nil)
        return (window, view)
    }

    /// A wheel notch as the verbs make it: a `CGEvent` at `base` of `window`, on screen.
    private static func wheel(at base: NSPoint, in window: NSWindow) throws -> NSEvent {
        let screen = window.convertPoint(toScreen: base)
        let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: -3, wheel2: 0, wheel3: 0))
        cg.location = CGPoint(x: screen.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - screen.y)
        cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
        cg.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
        return try #require(NSEvent(cgEvent: cg))
    }

    /// The local monitors see one event, of the window: an event made from a `CGEvent` names none before the send.
    @Test func aSynthesizedScrollPassesTheLocalMonitorsAsAnEventOfItsWindow() throws {
        let (window, _) = Self.window()
        defer { window.close() }
        var seen: [Bool] = []
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            seen.append(event.window === window)
            return event
        }
        defer { monitor.map(NSEvent.removeMonitor) }
        let event = try Self.wheel(at: NSPoint(x: 120, y: 60), in: window)
        try #require(event.window == nil, "the premise: an event made from a CGEvent names no window, whatever its window fields say")

        #expect(SyntheticInput.send(event, addressedTo: window))
        #expect(seen == [true], "the local monitors saw \(seen): one event, of the window")
    }

    /// The window's view gets it before the send returns, at its point in the window (a `CGEvent`'s is a screen point).
    @Test(.enabled("the application hands a scroll only to a window on a screen") { !NSScreen.screens.isEmpty })
    func aSynthesizedScrollReachesTheViewUnderItsPoint() throws {
        let (window, view) = Self.window()
        defer { window.close() }
        var seen: [NSPoint] = []
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            seen.append(event.locationInWindow)
            return event
        }
        defer { monitor.map(NSEvent.removeMonitor) }
        let base = NSPoint(x: 120, y: 60)
        #expect(SyntheticInput.send(try Self.wheel(at: base, in: window), addressedTo: window))
        #expect(seen == [base], "the local monitors saw the event at \(seen), not at its point in the window")
        #expect(view.scrolls == [base], "the view under the point got \(view.scrolls) before the send returned")
    }

    /// A monitor that takes the event keeps it from the view, as for a real one (the hover cards' own scroll).
    @Test(.enabled("the application hands a scroll only to a window on a screen") { !NSScreen.screens.isEmpty })
    func aMonitorThatTakesTheScrollKeepsItFromTheView() throws {
        let (window, view) = Self.window()
        defer { window.close() }
        let base = NSPoint(x: 120, y: 60)
        #expect(SyntheticInput.send(try Self.wheel(at: base, in: window), addressedTo: window))
        try #require(view.scrolls.count == 1, "with no monitor in the way the view gets the scroll")
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { _ in nil }
        defer { monitor.map(NSEvent.removeMonitor) }
        #expect(SyntheticInput.send(try Self.wheel(at: base, in: window), addressedTo: window))
        #expect(view.scrolls.count == 1, "a scroll a monitor took reached the view")
    }

    /// A sent event is the app's own input, never the person's: registered before the application dispatches it.
    @Test func aSentScrollIsNotThePersonsInput() throws {
        let (window, _) = Self.window()
        defer { window.close() }
        var users: [Bool] = []
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            users.append(SyntheticInput.isUserInput(event))
            return event
        }
        defer { monitor.map(NSEvent.removeMonitor) }
        SyntheticInput.send(try Self.wheel(at: NSPoint(x: 120, y: 60), in: window), addressedTo: window)
        #expect(users == [false])
    }

    /// An event that names another window is not sent: the caller decides what to do with it.
    @Test func anEventOfAnotherWindowIsNotSent() throws {
        let (window, view) = Self.window()
        let (other, _) = Self.window()
        defer { window.close(); other.close() }
        let event = try Self.wheel(at: NSPoint(x: 120, y: 60), in: other)
        #expect(SyntheticInput.send(event, addressedTo: other))
        #expect(!SyntheticInput.send(event, addressedTo: window))
        #expect(view.scrolls.isEmpty)
    }
}
#endif
