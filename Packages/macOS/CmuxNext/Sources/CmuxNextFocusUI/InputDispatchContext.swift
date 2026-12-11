public import AppKit
import CmuxNextCompat
public import CmuxNextSignposts

/// The input event being dispatched now: the one source the key router, the menu key gate, the action
/// signposts' input age and the key-down checks read.
///
/// `NSApplication.sendEvent` dispatches each event inside ``dispatching(_:_:)`` (the App's `CmuxApplication`),
/// and so does a key the App routes itself outside `sendEvent` (`debug.key`; a held key replayed: the key
/// router's `dispatchingSynthetic`). Nested dispatches (a synthetic event sent from inside another dispatch, a
/// menu or modal run loop) see the innermost event. `NSApp.currentEvent` is never read: it is the last event
/// AppKit dequeued, not the one given to `sendEvent`, and it keeps that event after its dispatch ends, so a socket
/// run later would report an old key press.
///
/// The App's composition root makes one and passes it to the application object and the key router:
///
/// ```swift
/// let inputDispatch = InputDispatchContext()
/// registry.dispatchingInputEvent = { inputDispatch.event }
/// ```
@MainActor
public final class InputDispatchContext {
    /// One dispatch in progress: its event, whether it is a timed scroll, and whether the layout took it.
    private struct Dispatch {
        let event: NSEvent
        let isScroll: Bool
        var layoutTook = false
    }

    /// How long after a scroll event a scroll still counts as under way (``scrollUnderWay``), in seconds. While
    /// content moves, a gesture and its momentum send an event each frame (8 to 17 ms apart), so 100 ms with no
    /// event means that nothing scrolls: the momentum ended, or the fingers rest. It spans a few dropped events,
    /// and it has no end event to miss: a gesture whose end went to another run loop holds nothing for longer.
    public static let scrollGap: TimeInterval = 0.1

    private var stack: [Dispatch] = []
    /// Times each scroll event dispatched here to the frame that shows it (`key.scroll_frame`).
    private let scrollFrames: any ScrollFrameTiming
    /// Seconds since boot (tests pass their own).
    private let uptime: () -> TimeInterval
    /// When the last scroll event was dispatched here, on ``uptime``.
    private var lastScroll: TimeInterval?
    /// When the last event a person acts with (a key, a button, a drag, a scroll, a gesture) was dispatched here, on
    /// ``uptime``.
    private var lastInput: TimeInterval?
    /// How many such events were dispatched here. Work that is only for a person who acts (the New Tab pool's pictures
    /// of its parked pages) compares it with the count it last worked at: none came, nobody acted.
    public private(set) var inputCount = 0
    /// Called at each such event, before it is dispatched (one owner: the New Tab pool, which then asks for a turn at
    /// rest when the pictures of its parked pages are old). It runs in every key's turn: a compare, nothing more.
    public var onInput: (@MainActor () -> Void)?
    #if DEBUG || CMUX_BENCH_HOOKS
    /// The events dispatched here since launch (``debugReport``).
    public private(set) var debugCounts = DebugCounts()
    #endif

    /// A context with no event being dispatched.
    ///
    /// - Parameters:
    ///   - scrollFrames: Times each scroll event dispatched here (the App passes ``ScrollFrameSignpost``; the
    ///     default records nothing).
    ///   - uptime: Seconds since boot, the clock of ``scrollUnderWay`` (tests pass their own).
    public init(scrollFrames: any ScrollFrameTiming = NoScrollFrameTiming(),
                uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.scrollFrames = scrollFrames
        self.uptime = uptime
    }

    /// The layout took the scroll event being dispatched (a strip, row, area or canvas scroll): its timing
    /// ends `target=layout`. Called by the layout's scroll routing; nothing between dispatches.
    public func noteLayoutTookScroll() {
        guard !stack.isEmpty else { return }
        stack[stack.count - 1].layoutTook = true
    }

    /// The innermost event being dispatched, nil between dispatches.
    public var event: NSEvent? { stack.last?.event }

    /// Whether the innermost event being dispatched is a key-down.
    public var isKeyDown: Bool { stack.last?.event.type == .keyDown }

    /// Whether a scroll is under way: a scroll event (a gesture's, its momentum's, a wheel's notch) was dispatched
    /// here in the last ``scrollGap``. The frames that show a scroll come between its events, when none is in dispatch.
    public var scrollUnderWay: Bool { lastScroll.map { uptime() - $0 < Self.scrollGap } ?? false }

    /// Whether the person's input is under way: an event is in dispatch, or a scroll is under way. Background work
    /// that must not add its time to an input's frame reads it (the New Tab pool's refill). The frame after a key's
    /// dispatch is not covered: a key has no event that says its frame was shown.
    public var inputUnderWay: Bool { event != nil || scrollUnderWay }

    /// Whether the person's input has rested for `rest`: none is under way (``inputUnderWay``) and no key, button,
    /// drag, scroll or gesture event was dispatched here in that time (a real one, or one the App routes itself:
    /// `debug.key`, `debug.mouse`). Work on content nobody sees that would hold the main thread for a frame or more
    /// (the New Tab pool's parked pages) waits for it, so it lands in no frame of what the person is doing.
    public func inputQuiet(for rest: Duration) -> Bool {
        guard !inputUnderWay else { return false }
        let (seconds, attoseconds) = rest.components
        return lastInput.map { uptime() - $0 >= Double(seconds) + Double(attoseconds) / 1e18 } ?? true
    }

    /// The event types that count as the person acting (``inputQuiet(for:)``). A pointer that only moves does not.
    private static let actingTypes: Set<NSEvent.EventType> = [
        .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged, .rightMouseDragged,
        .otherMouseDragged, .scrollWheel, .magnify, .swipe, .rotate, .smartMagnify,
    ]

    /// Runs `body` with `event` as the event being dispatched. A scroll event is timed to the frame that shows
    /// it (`key.scroll_frame`): from its dispatch to the commit that ends the turn, with who took it.
    ///
    /// - Parameters:
    ///   - event: The event `body` dispatches.
    ///   - body: The dispatch.
    /// - Returns: What `body` returns.
    /// - Throws: What `body` throws.
    public func dispatching<T>(_ event: NSEvent, _ body: () throws -> T) rethrows -> T {
        let isScroll = event.type == .scrollWheel
        if isScroll {
            scrollFrames.begin(phase: scrollFramePhase(of: event), eventTimestamp: event.timestamp)
            lastScroll = uptime()
        }
        if isScroll || Self.actingTypes.contains(event.type) {
            lastInput = uptime()
            inputCount &+= 1
            onInput?()
        }
        stack.append(Dispatch(event: event, isScroll: isScroll))
        defer {
            let dispatch = stack.removeLast()
            if dispatch.isScroll { scrollFrames.end(target: dispatch.layoutTook ? .layout : .content) }
            #if DEBUG || CMUX_BENCH_HOOKS
            debugCounts.count(event.type, layoutTook: dispatch.layoutTook)
            #endif
        }
        return try body()
    }
}

#if DEBUG || CMUX_BENCH_HOOKS
extension InputDispatchContext {
    /// The events dispatched through a context since launch, by kind: how a bench proves that the input it synthesized
    /// reached the context the app asks whether a person's input is under way (`debug.input_dispatch`). Each event
    /// counts when its dispatch ends.
    public struct DebugCounts: Sendable, Equatable {
        public var scrolls = 0
        /// Of ``scrolls``, those the layout took (``InputDispatchContext/noteLayoutTookScroll()``).
        public var scrollsLayoutTook = 0
        public var keyDowns = 0
        /// Mouse-button presses, any button.
        public var clicks = 0
        /// Every other event: key-ups, moves, drags, releases, flag changes.
        public var others = 0

        public init() {}

        mutating func count(_ type: NSEvent.EventType, layoutTook: Bool) {
            switch type {
            case .scrollWheel: scrolls += 1; if layoutTook { scrollsLayoutTook += 1 }
            case .keyDown: keyDowns += 1
            case .leftMouseDown, .rightMouseDown, .otherMouseDown: clicks += 1
            default: others += 1
            }
        }
    }

    /// `debug.input_dispatch`'s part from this context: whether an event is in dispatch now, whether a scroll or any
    /// input is under way (``scrollUnderWay``, ``inputUnderWay``: what background work asks before it runs), and the
    /// counts since launch. A bench reads it before and after the input it synthesizes.
    public var debugReport: [String: Any] {
        ["in_dispatch": event != nil, "scroll_under_way": scrollUnderWay, "input_under_way": inputUnderWay,
         "dispatched": ["scrolls": debugCounts.scrolls, "scrolls_layout_took": debugCounts.scrollsLayoutTook,
                        "key_downs": debugCounts.keyDowns, "clicks": debugCounts.clicks, "others": debugCounts.others]]
    }

    /// Sends a synthesized scroll to `window` where the app gets a real one, before this returns (`SyntheticInput.send`).
    /// `appDispatches`: the application's own `sendEvent` dispatches inside this context (the App's does; a test's
    /// plain application does not, so this does). True when the layout took the scroll, false when it went on to the
    /// window; nil, with nothing sent, when the event cannot be addressed to `window`.
    public func debugSendScroll(_ event: NSEvent, to window: NSWindow, appDispatches: Bool) -> Bool? {
        let took = debugCounts.scrollsLayoutTook
        let sent = appDispatches ? SyntheticInput.send(event, addressedTo: window)
            : dispatching(event) { SyntheticInput.send(event, addressedTo: window) }
        return sent ? debugCounts.scrollsLayoutTook > took : nil
    }
}
#endif

/// Which part of a scroll `event` is: momentum first (a coast carries no gesture phase), then the gesture
/// phase, and a mouse-wheel notch when it has neither.
private func scrollFramePhase(of event: NSEvent) -> ScrollFramePhase {
    if !event.momentumPhase.isEmpty { return .momentum }
    let phase = event.phase
    if phase.isEmpty { return .wheel }
    if phase.contains(.mayBegin) { return .touch }
    if phase.contains(.began) { return .began }
    if phase.contains(.ended) || phase.contains(.cancelled) { return .ended }
    return .changed
}
