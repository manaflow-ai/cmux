#if DEBUG
import AppKit
import CmuxNextWakeups

/// Input for checks (`debug.remote_layer` in DEV builds): each event goes through the pane view's own event methods,
/// as AppKit calls them for the person's pointer, trackpad and keyboard, so a check needs no real input device and
/// never moves the person's pointer or focus.
extension RemoteLayerPaneView {
    /// One input event through this view's own event methods (`debug.remote_layer` `input`; the `case`s below
    /// lists the events). Nil, or why it could not.
    public func debugInput(_ params: [String: Any]) -> String? {
        let view = self
        guard let window = view.window else { return "the pane is not in a window" }
        func number(_ name: String, _ fallback: Double = 0) -> Double { (params[name] as? NSNumber)?.doubleValue ?? fallback }
        func int(_ name: String) -> Int? { (params[name] as? NSNumber)?.intValue }
        func string(_ name: String) -> String? { params[name] as? String }
        func bool(_ name: String) -> Bool? { (params[name] as? NSNumber)?.boolValue }
        func point(_ xName: String = "x", _ yName: String = "y") -> NSPoint {
            view.convert(NSPoint(x: number(xName), y: view.bounds.height - number(yName)), to: nil)
        }
        func mouse(_ type: NSEvent.EventType, at location: NSPoint, count: Int = 1) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count,
                               pressure: type == .leftMouseDown || type == .leftMouseDragged ? 1 : 0)
        }
        switch string("event") {
        case "click":
            let at = point(), count = int("count") ?? 1
            switch string("button") {
            case "right":
                guard let down = mouse(.rightMouseDown, at: at, count: count), let up = mouse(.rightMouseUp, at: at, count: count) else { return "no event" }
                view.rightMouseDown(with: down)
                view.rightMouseUp(with: up)
            default:
                guard let down = mouse(.leftMouseDown, at: at, count: count), let up = mouse(.leftMouseUp, at: at, count: count) else { return "no event" }
                view.mouseDown(with: down)
                view.mouseUp(with: up)
            }
        case "drag":
            let from = point(), to = point("to_x", "to_y")
            guard let down = mouse(.leftMouseDown, at: from) else { return "no event" }
            view.mouseDown(with: down)
            for step in 1...8 {
                let t = Double(step) / 8
                if let drag = mouse(.leftMouseDragged, at: NSPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)) {
                    view.mouseDragged(with: drag)
                }
            }
            if let up = mouse(.leftMouseUp, at: to) { view.mouseUp(with: up) }
        case "down", "dragged", "up":
            // A drag one event at a time, paced by the caller: a slider dragged at 60 or 120 events a second.
            let kind: NSEvent.EventType = switch string("event") {
            case "down": .leftMouseDown
            case "up": .leftMouseUp
            default: .leftMouseDragged
            }
            guard let event = mouse(kind, at: point()) else { return "no event" }
            switch kind {
            case .leftMouseDown: view.mouseDown(with: event)
            case .leftMouseUp: view.mouseUp(with: event)
            default: view.mouseDragged(with: event)
            }
        case "move":
            guard let event = mouse(.mouseMoved, at: point(), count: 0) else { return "no event" }
            view.mouseMoved(with: event)
        case "exit":
            guard let event = mouse(.mouseMoved, at: .zero, count: 0) else { return "no event" }
            view.mouseExited(with: event)
        case "scroll":
            let precise = bool("precise") != false
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: precise ? .pixel : .line, wheelCount: 2,
                                   wheel1: Int32(number("dy")), wheel2: Int32(number("dx")), wheel3: 0) else { return "no event" }
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(int("phase") ?? (precise ? 2 : 0)))
            guard let base = NSEvent(cgEvent: cg) else { return "no event" }
            view.scrollWheel(with: DebugLocatedEvent(base: base, type: .scrollWheel, location: point(), windowNumber: window.windowNumber))
        case "magnify", "rotate", "swipe", "smart_magnify", "pressure":
            let event = DebugGestureEvent(kind: string("event") ?? "", location: point(), windowNumber: window.windowNumber,
                                          amount: number("amount"), degrees: number("degrees"), dx: number("dx"), dy: number("dy"),
                                          pressure: number("pressure"), stage: int("stage") ?? 1)
            switch event.type {
            case .magnify: view.magnify(with: event)
            case .rotate: view.rotate(with: event)
            case .swipe: view.swipe(with: event)
            case .smartMagnify: view.smartMagnify(with: event)
            default: view.pressureChange(with: event)
            }
        case "key":
            let chars = string("chars") ?? ""
            let mods = NSEvent.ModifierFlags(rawValue: UInt(int("mods") ?? 0))
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil, characters: chars,
                                                   charactersIgnoringModifiers: chars, isARepeat: false,
                                                   keyCode: UInt16(int("code") ?? 0)) else { return "no event" }
                if type == .keyDown, mods.contains(.command) || mods.contains(.control) {
                    _ = view.performKeyEquivalent(with: event)
                } else if type == .keyDown {
                    view.keyDown(with: event)
                } else {
                    view.keyUp(with: event)
                }
            }
        case "text":
            view.insertText(string("text") ?? "", replacementRange: NSRange(location: NSNotFound, length: 0))
        case "compose":
            let marked = string("marked") ?? ""
            view.setMarkedText(marked, selectedRange: NSRange(location: (marked as NSString).length, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
            if let text = string("text") {
                view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            }
        case "edit":
            view.sendEdit(string("action") ?? "copy:")
        case "drop":
            let info = DebugDragInfo(location: point(), window: window, text: string("text"),
                                     file: string("file").map { URL(fileURLWithPath: $0) })
            _ = view.draggingEntered(info)
            _ = view.draggingUpdated(info)
            _ = view.performDragOperation(info)
        default:
            return "unknown event \(string("event") ?? "")"
        }
        return nil
    }
}

extension RemoteLayerPaneView {
    /// The pane's rect on screen, `[x, y, width, height]` in AppKit screen points (bottom-left origin): where a check
    /// crops a recording of the display to the pane.
    var debugScreenRect: [Double] {
        guard let window else { return [] }
        let rect = window.convertToScreen(convert(bounds, to: nil))
        return [rect.minX, rect.minY, rect.width, rect.height]
    }
}

/// A scroll event at a point of the window (one made from a CGEvent has none).
private nonisolated final class DebugLocatedEvent: NSEvent {
    private let base: NSEvent
    private let kind: NSEvent.EventType
    private let location: NSPoint
    private let number: Int

    init(base: NSEvent, type: NSEvent.EventType, location: NSPoint, windowNumber: Int) {
        self.base = base
        kind = type
        self.location = location
        number = windowNumber
        super.init()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override var type: NSEvent.EventType { kind }
    override var locationInWindow: NSPoint { location }
    override var windowNumber: Int { number }
    override var modifierFlags: NSEvent.ModifierFlags { [] }
    override var scrollingDeltaX: CGFloat { base.scrollingDeltaX }
    override var scrollingDeltaY: CGFloat { base.scrollingDeltaY }
    override var hasPreciseScrollingDeltas: Bool { base.hasPreciseScrollingDeltas }
    override var phase: NSEvent.Phase { base.phase }
    override var momentumPhase: NSEvent.Phase { [] }
}

/// A trackpad gesture event (AppKit has no public initializer for them).
private nonisolated final class DebugGestureEvent: NSEvent {
    private let kind: String
    private let location: NSPoint
    private let number: Int
    private let amount, degrees, dx, dy, force: Double
    private let level: Int

    init(kind: String, location: NSPoint, windowNumber: Int, amount: Double, degrees: Double, dx: Double, dy: Double, pressure: Double, stage: Int) {
        self.kind = kind
        self.location = location
        number = windowNumber
        self.amount = amount
        self.degrees = degrees
        self.dx = dx
        self.dy = dy
        force = pressure
        level = stage
        super.init()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override var type: NSEvent.EventType {
        switch kind {
        case "magnify": .magnify
        case "rotate": .rotate
        case "swipe": .swipe
        case "smart_magnify": .smartMagnify
        default: .pressure
        }
    }
    override var locationInWindow: NSPoint { location }
    override var windowNumber: Int { number }
    override var modifierFlags: NSEvent.ModifierFlags { [] }
    override var phase: NSEvent.Phase { .changed }
    override var magnification: CGFloat { amount }
    override var rotation: Float { Float(degrees) }
    override var deltaX: CGFloat { dx }
    override var deltaY: CGFloat { dy }
    override var pressure: Float { Float(force) }
    override var stage: Int { level }
}

extension RemoteLayerPaneView {
    /// `debug.remote_layer {op: "ring", on}`: a 2-point cyan border on the pane's edge over the helper's picture, and
    /// red where the picture leaves the pane uncovered. Both change in the pane's own commits, so a recording of a
    /// resize shows, frame by frame, whether the helper's picture (the sample's `--resize-markers` edge) fits the pane.
    public func debugRing(_ on: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.borderColor = on ? CGColor(srgbRed: 0, green: 1, blue: 1, alpha: 1) : nil // colour-allow: a DEV measurement mark a recording's analysis looks for, not UI
        layer?.borderWidth = on ? 2 : 0
        layer?.backgroundColor = on ? CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1) : nil // colour-allow: a DEV measurement mark a recording's analysis looks for, not UI
        CATransaction.commit()
    }

    /// `debug.remote_layer {op: "sweep", seconds, period}`: resizes the pane's window on every display frame for
    /// `seconds`, its top-left corner fixed, between its size now and 55% of it, as a person dragging the window's
    /// corner does. Returns at once; the window is back at its size when the sweep ends.
    public func debugSweep(seconds: Double, period: Double) -> String? {
        guard let window else { return "the pane is not in a window" }
        // The sweep holds itself (its frame client's tick) until it ends.
        DebugWindowSweep(window: window, seconds: seconds, period: period).start(in: self)
        return nil
    }
}

/// Resizes one window on its display's frames (``RemoteLayerPaneView/debugSweep(seconds:period:)``), as a client of the
/// window's frame scheduler.
@MainActor
private final class DebugWindowSweep {
    private weak var window: NSWindow?
    private let base: NSRect
    private let seconds: Double
    private let period: Double
    private var frames: FrameClient?
    private var started: CFTimeInterval?

    init(window: NSWindow, seconds: Double, period: Double) {
        self.window = window
        base = window.frame
        self.seconds = seconds
        self.period = max(period, 0.2)
    }

    func start(in view: NSView) {
        // The client's closures hold the sweep while it ticks; the sweep lets the client go when it ends or its window
        // closes.
        let frames = FrameClient(owner: "debug.remote_layer.sweep", scheduler: { [weak view] in view.map(FrameScheduler.forView) ?? .app },
                                 dropped: { self.frames = nil }) { tick in self.step(at: tick.timestamp) }
        self.frames = frames
        frames.activate()
    }

    /// One frame of the sweep; false once it is over and the window is back at its size.
    private func step(at time: CFTimeInterval) -> Bool {
        let started = started ?? time
        self.started = started
        let elapsed = time - started
        guard let window, elapsed < seconds else {
            window?.setFrame(base, display: true)
            frames = nil
            return false
        }
        let wide = (sin(2 * .pi * elapsed / period) + 1) / 2, tall = (sin(2 * .pi * elapsed / (period * 1.37)) + 1) / 2
        let width = base.width * (0.55 + 0.45 * wide), height = base.height * (0.55 + 0.45 * tall)
        window.setFrame(NSRect(x: base.minX, y: base.maxY - height, width: width, height: height), display: true)
        return true
    }
}

/// A drag of text or a file over the pane.
@MainActor
private final class DebugDragInfo: NSObject, @preconcurrency NSDraggingInfo {
    let draggingPasteboard = NSPasteboard(name: NSPasteboard.Name("cmux.debug.remote-layer-drag"))
    let draggingLocation: NSPoint
    private weak var target: NSWindow?
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    let springLoadingHighlight: NSSpringLoadingHighlight = .none

    init(location: NSPoint, window: NSWindow, text: String?, file: URL?) {
        draggingLocation = location
        target = window
        draggingPasteboard.clearContents()
        if let file { draggingPasteboard.writeObjects([file as NSURL]) } else { draggingPasteboard.setString(text ?? "", forType: .string) }
    }

    var draggingDestinationWindow: NSWindow? { target }
    var draggingSourceOperationMask: NSDragOperation { [.copy, .generic] }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 0 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}
#endif
