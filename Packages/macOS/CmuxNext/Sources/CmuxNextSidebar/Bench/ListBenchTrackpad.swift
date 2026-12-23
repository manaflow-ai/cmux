#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextWakeups
import CoreGraphics

/// A trackpad fling as the window server delivers one: scroll-wheel events in pixels, continuous, the finger's part
/// (began, changed, ended) then the momentum's (begin, continue, end), one event each 1/120 s. The bench's `trackpad`
/// phase sends them through the app's own event routing (`NSApp.sendEvent`) from main-queue deadlines, outside the
/// display link's callback, as real events come; the list scrolls as a person's fling scrolls it, with the pointer
/// where it rests.
///
/// The display-link-driven `fling` phase moves the clip inside the display link's callback; a person's trackpad moves
/// it in an event's turn. r22 draws the Metal list's frame inside the update cycle by two hooks, one for each path
/// (`SidebarMetalList.commitDraw`): this phase measures the event path on pixels.
enum ListBenchTrackpad {
    /// One event's part of the gesture (the CGEvent scroll and momentum phase values).
    enum Part: Equatable {
        case began, changed, ended, momentumBegan, momentum, momentumEnded

        var scrollPhase: Int64 {
            switch self {
            case .began: 1
            case .changed: 2
            case .ended: 4
            default: 0
            }
        }

        var momentumPhase: Int64 {
            switch self {
            case .momentumBegan: 1
            case .momentum: 2
            case .momentumEnded: 3
            default: 0
            }
        }
    }

    struct Event: Equatable {
        var part: Part
        /// Pixels this event scrolls; negative moves the list's content up (toward its end).
        var delta: Double
    }

    /// `flings` flings toward the list's end, each: the finger's `strokes` events of `stroke` px, then momentum from
    /// that speed losing `decay` of it each event until under half a pixel, then `pause` events of nothing.
    static func script(flings: Int = 4, strokes: Int = 10, stroke: Double = 40, decay: Double = 0.03,
                       pause: Int = 24) -> [Event?] {
        var events: [Event?] = []
        for _ in 0..<flings {
            events.append(Event(part: .began, delta: -stroke / 4))
            for _ in 0..<strokes { events.append(Event(part: .changed, delta: -stroke)) }
            events.append(Event(part: .ended, delta: 0))
            var speed = stroke
            events.append(Event(part: .momentumBegan, delta: -speed))
            while speed * (1 - decay) >= 0.5 {
                speed *= 1 - decay
                events.append(Event(part: .momentum, delta: -speed.rounded()))
            }
            events.append(Event(part: .momentumEnded, delta: 0))
            events.append(contentsOf: [Event?](repeating: nil, count: pause))
        }
        return events
    }

    /// The event for `event` at the pointer's place in `window` (global, top-left origin), routed to that window.
    static func make(_ event: Event, in window: NSWindow) -> NSEvent? {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                               wheel1: Int32(event.delta.rounded()), wheel2: 0, wheel3: 0) else { return nil }
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: event.part.scrollPhase)
        cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: event.part.momentumPhase)
        cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(event.delta.rounded()))
        cg.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: event.delta)
        let mouse = NSEvent.mouseLocation
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        cg.location = CGPoint(x: mouse.x, y: top - mouse.y)
        cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
        cg.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
        return NSEvent(cgEvent: cg)
    }
}

/// Sends a trackpad script one entry each 1/120 s (nil: no event that step) from a main-queue deadline
/// (`DemandTimer`), outside the display link's callback, as the window server's events come. Each deadline is on the
/// 1/120 s grid from the start, so a late step does not push the rest back.
@MainActor
final class ListBenchTrackpadPlayer {
    private var events: [ListBenchTrackpad.Event?]
    private weak var window: NSWindow?
    private let timer = DemandTimer(owner: "list-bench-trackpad")
    private var started = ContinuousClock.now
    private var step = 0
    private(set) var sent = 0, unrouted = 0
    private(set) var done = true

    init(_ events: [ListBenchTrackpad.Event?], window: NSWindow) {
        self.events = events.reversed()
        self.window = window
    }

    func start() {
        done = false
        started = .now
        step = 0
        arm()
    }

    private func arm() {
        step += 1
        let due = started + .microseconds(8_333 * step)
        let wait = max(.zero, due - .now)
        timer.schedule(after: wait) { @MainActor [weak self] in self?.send() }
    }

    private func send() {
        guard let next = events.popLast(), let window else {
            done = true
            return
        }
        if let event = next, let made = ListBenchTrackpad.make(event, in: window) {
            sent += 1
            if made.window === window {
                NSApp.sendEvent(made)
            } else {
                // No window on the event (the CGEvent's window fields not taken): the view under the pointer takes it.
                unrouted += 1
                let point = window.convertPoint(fromScreen: NSEvent.mouseLocation)
                window.contentView?.hitTest(window.contentView?.convert(point, from: nil) ?? point)?.scrollWheel(with: made)
            }
        }
        arm()
    }
}
#endif
