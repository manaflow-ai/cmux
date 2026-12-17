import AppKit
import CmuxRemoteLayerWire

/// Replays cmux's input on the helper's window, as AppKit would have delivered it had the person used the helper's own
/// window. Which route each kind takes, and why (each was checked against AppKit on macOS 26 and 27):
///
/// - Clicks and drags are posted to the application's event queue: AppKit routes them to the window by number, and a
///   control's own tracking loop (`NSButton`, `NSSlider`, a text selection drag) pulls the drags and the up from that
///   queue while the down is still being handled.
/// - Keys go to the window directly: the window server never made it key, so `NSApp.keyWindow` is nil and a posted
///   key event would be dropped. Text from cmux's input method goes to the first responder's `NSTextInputClient`.
/// - Scrolls and gestures go to the view under the point (`hitTest`) and up its responder chain, as AppKit sends them.
/// - Hover is computed here (``RemoteLayerHover``): AppKit drives tracking areas from the window server's pointer,
///   which never enters this window.
/// - A popover, a sheet or an alert of the helper's over the pane (``RemoteLayerOverlays``) gets what happens over it,
///   and the keys while it is up (``RemoteLayerInput+Overlays``).
@MainActor
final class RemoteLayerInput {
    let window: RemoteLayerWindow
    let hover: RemoteLayerHover
    private var eventNumber = 0
    /// Buttons down now, NSEvent's bit order (1 left, 2 right, 4 other).
    private var pressedButtons = 0
    /// The helper's popovers, sheets and alerts over the pane.
    weak var overlays: RemoteLayerOverlays?
    /// Tooltips for the view under the pointer.
    var tooltips: RemoteLayerTooltips?
    /// Hover in each overlay window the pointer has been over (``hover(for:)``).
    var overlayHovers: [ObjectIdentifier: (window: () -> NSWindow?, hover: RemoteLayerHover)] = [:]
    /// The window the pointer is over, and the one that got the button that is down.
    weak var hovered: NSWindow?
    private weak var pressed: NSWindow?
    /// The button went down where a sheet or an alert blocks the pane: its drags and its up go nowhere.
    private var swallowing = false

    init(window: RemoteLayerWindow) {
        self.window = window
        hover = RemoteLayerHover(window: window)
    }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: Mouse

    func mouse(_ m: RemoteLayerMessage.Mouse) {
        let flags = NSEvent.ModifierFlags(rawValue: m.modifiers)
        let target = route(x: m.x, y: m.y)
        switch m.kind {
        case .moved, .entered:
            pointerMoved(to: target, flags: flags, timestamp: now)
            return
        case .exited:
            pointerExited(flags: flags, timestamp: now)
            return
        case .down, .up, .dragged:
            break
        }
        let type: NSEvent.EventType
        let bit = m.button == 0 ? 1 : (m.button == 1 ? 2 : 4)
        switch (m.kind, m.button) {
        case (.down, 0): type = .leftMouseDown
        case (.down, 1): type = .rightMouseDown
        case (.down, _): type = .otherMouseDown
        case (.up, 0): type = .leftMouseUp
        case (.up, 1): type = .rightMouseUp
        case (.up, _): type = .otherMouseUp
        case (_, 0): type = .leftMouseDragged
        case (_, 1): type = .rightMouseDragged
        default: type = .otherMouseDragged
        }
        if m.kind == .down {
            tooltips?.acted()
            if pressedButtons == 0 {
                // A click in the pane outside a popover closes it, and still does what it would have.
                if target?.window === window { overlays?.closeTransient() }
                pressed = target?.window
                swallowing = target == nil
            }
            pressedButtons |= bit
        }
        if m.kind == .up { pressedButtons &= ~bit }
        // The window that got the down gets its drags and its up, wherever the pointer went.
        let destination = swallowing ? nil : (pressed ?? target?.window)
        if m.kind == .up, pressedButtons == 0 {
            pressed = nil
            swallowing = false
        }
        guard let destination else { return }
        let point = destination === target?.window ? (target?.point ?? .zero)
            : destination.convertPoint(fromScreen: window.convertPoint(toScreen: window.windowPoint(x: m.x, y: m.y)))
        eventNumber += 1
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: now,
                                             windowNumber: destination.windowNumber, context: nil, eventNumber: eventNumber,
                                             clickCount: max(m.clicks, m.kind == .dragged ? 0 : 1),
                                             pressure: Float(m.kind == .up ? 0 : max(m.pressure, m.kind == .down ? 1 : 0)))
        else { return }
        NSApp.postEvent(event, atStart: false)
    }

    // MARK: Scroll

    /// NSEvent's phase bits as Core Graphics' scroll phase (they differ: NSEvent changed is 4, CGScrollPhase's 2).
    static func cgScrollPhase(_ phase: NSEvent.Phase) -> Int64 {
        if phase.contains(.began) { return 1 }
        if phase.contains(.changed) || phase.contains(.stationary) { return 2 }
        if phase.contains(.ended) { return 4 }
        if phase.contains(.cancelled) { return 8 }
        if phase.contains(.mayBegin) { return 128 }
        return 0
    }

    static func cgMomentumPhase(_ phase: NSEvent.Phase) -> Int64 {
        if phase.contains(.began) { return 1 }
        if phase.contains(.changed) || phase.contains(.stationary) { return 2 }
        if phase.contains(.ended) || phase.contains(.cancelled) { return 3 }
        return 0
    }

    /// Scrolls go to the view under the point, never through the window server, so the helper's scroll views take
    /// each one on the main thread (``RemoteLayerScrolling``).
    func scroll(_ s: RemoteLayerMessage.Scroll) {
        RemoteLayerScrolling.useMainThreadScrolling()
        tooltips?.acted()
        guard let at = route(x: s.x, y: s.y), let event = Self.scrollEvent(s, at: at.point, in: at.window) else { return }
        target(at: at.point, in: at.window)?.scrollWheel(with: event)
    }

    /// cmux's scroll as a real scroll event at `point` in `window`. Real, not a subclass that overrides the public
    /// properties: AppKit's scroll handling reads the event's own storage through private methods, and a subclass has
    /// none (2026-12-11: a trackpad scroll over a text view aborted the helper in
    /// `-[NSEvent _unacceleratedScrollingDeltaX]`, "Invalid message sent to event NullEvent"). An event made from a
    /// CGEvent names no window, and no public field gives it one; the window goes in through `_window` when NSEvent has
    /// that ivar, the location is the window point, which such an event reports as `locationInWindow` (a location on
    /// screen would be reported as is). Without the ivar the event has no window and the same `locationInWindow`.
    static func scrollEvent(_ s: RemoteLayerMessage.Scroll, at point: NSPoint, in window: NSWindow) -> NSEvent? {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: s.precise ? .pixel : .line, wheelCount: 2,
                               wheel1: Int32(s.dy.rounded()), wheel2: Int32(s.dx.rounded()), wheel3: 0) else { return nil }
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: s.precise ? 1 : 0)
        // Fractional deltas: the fixed-point and point fields carry what the integer wheel fields round away.
        cg.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: s.dy)
        cg.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: s.dx)
        cg.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: s.dy)
        cg.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: s.dx)
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: cgScrollPhase(NSEvent.Phase(rawValue: s.phase)))
        cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: cgMomentumPhase(NSEvent.Phase(rawValue: s.momentum)))
        cg.flags = CGEventFlags(rawValue: UInt64(s.modifiers))
        // Core Graphics' space runs down from the top of the main screen, Cocoa's up from its bottom: the event turns
        // it back into `point`.
        cg.location = CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.height ?? 0) - point.y)
        cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
        cg.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
        guard let event = NSEvent(cgEvent: cg) else { return nil }
        if eventWindowIsSettable {
            // crash-allow: KVC on the ivar eventWindowIsSettable proved is there, holds an object and is open to KVC
            event.setValue(window, forKey: "_window")
        }
        return event
    }

    /// Whether key-value coding can set NSEvent's `_window`: the ivar is there, holds an object, and the class lets
    /// KVC set ivars directly. Each would otherwise raise (an unknown key, or a window unboxed as a number).
    static let eventWindowIsSettable: Bool = {
        guard NSEvent.accessInstanceVariablesDirectly, let ivar = class_getInstanceVariable(NSEvent.self, "_window"),
              let type = ivar_getTypeEncoding(ivar) else { return false }
        return String(cString: type).hasPrefix("@")
    }()

    // MARK: Gestures

    func gesture(_ g: RemoteLayerMessage.Gesture) {
        guard let at = route(x: g.x, y: g.y) else { return }
        let event = RemoteLayerGestureEvent(g, at: at.point, in: at.window, number: at.window.windowNumber, timestamp: now)
        guard let view = target(at: at.point, in: at.window) else { return }
        switch g.kind {
        case .magnify: view.magnify(with: event)
        case .rotate: view.rotate(with: event)
        case .swipe: view.swipe(with: event)
        case .smartMagnify: view.smartMagnify(with: event)
        case .pressure: view.pressureChange(with: event)
        }
    }

    /// The view a located event goes to: the deepest view of `window` under `point`, else its content view.
    func target(at point: NSPoint, in window: NSWindow) -> NSView? {
        guard let content = window.contentView else { return nil }
        return content.hitTest(content.superview?.convert(point, from: nil) ?? point) ?? content
    }

    // MARK: Keys and text

    func key(_ k: RemoteLayerMessage.Key) {
        let type: NSEvent.EventType = switch k.kind {
        case .down: .keyDown
        case .up: .keyUp
        case .flagsChanged: .flagsChanged
        }
        let flags = NSEvent.ModifierFlags(rawValue: k.modifiers)
        if type == .keyDown { tooltips?.acted() }
        // A popover, a sheet or an alert over the pane has the keys while it is up.
        let window = keyWindow
        guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: now,
                                           windowNumber: window.windowNumber, context: nil,
                                           characters: k.kind == .flagsChanged ? "" : k.characters,
                                           charactersIgnoringModifiers: k.kind == .flagsChanged ? "" : k.charactersIgnoringModifiers,
                                           isARepeat: k.isRepeat, keyCode: k.keyCode) else { return }
        // A shortcut cmux did not take: the helper's views and menu get it as a key equivalent first, as in an app.
        if type == .keyDown, flags.contains(.command) || flags.contains(.control) {
            if window.performKeyEquivalent(with: event) { return }
            if NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return }
        }
        // AppKit is in a tracking loop (a menu the view opened, a control tracking the mouse): that loop reads the
        // event queue, not `sendEvent`, so the key goes there. The person's keys reach cmux, never the helper, so this
        // is how they get to an open menu: arrows move in it, Return picks, Escape closes it.
        if RunLoop.current.currentMode == .eventTracking {
            NSApp.postEvent(event, atStart: false)
            return
        }
        window.sendEvent(event)
    }

    /// The first responder when it takes text, else nil.
    var textClient: (any NSTextInputClient & NSResponder)? {
        keyWindow.firstResponder as? (any NSTextInputClient & NSResponder)
    }

    func text(_ t: RemoteLayerMessage.TextInput) {
        let replacement = NSRange(location: t.replacementLocation, length: t.replacementLength)
        if t.op == .command {
            // crash-allow: an input method command (insertNewline:, moveLeft:...): doCommand / tryToPerform ignore one no responder implements
            let selector = NSSelectorFromString(t.command)
            if let client = textClient { client.doCommand(by: selector) } else { _ = keyWindow.firstResponder?.tryToPerform(selector, with: nil) }
            return
        }
        guard let client = textClient else { return }
        switch t.op {
        case .insert: client.insertText(t.text, replacementRange: replacement)
        case .mark: client.setMarkedText(t.text, selectedRange: NSRange(location: t.selectedLocation, length: t.selectedLength),
                                         replacementRange: replacement)
        case .unmark: client.unmarkText()
        case .command: break
        }
    }

    /// The text state cmux needs to run its input method for the helper: does the first responder take text, and
    /// where is its caret (points from the pane's top left).
    /// AppKit runs a tracking loop on the main thread (a menu the view opened, a control tracking the mouse). Hover
    /// waits for it to end, as the window under an open menu does in an app.
    var tracking = false {
        didSet {
            hover.frozen = tracking
            overlayHovers.values.forEach { $0.hover.frozen = tracking }
            tooltips?.suspended = tracking
        }
    }

    func textState() -> RemoteLayerMessage.TextState {
        // While a menu is open its loop takes the keys: cmux then sends them raw (``key(_:)`` posts them to that loop)
        // instead of as text commands for the field under the menu.
        guard !tracking, let client = textClient, let content = window.contentView else { return .init(accepts: false) }
        let selected = client.selectedRange()
        var actual = NSRange(location: NSNotFound, length: 0)
        let screenRect = selected.location == NSNotFound ? .zero : client.firstRect(forCharacterRange: selected, actualRange: &actual)
        let local = screenRect == .zero ? .zero : content.convert(window.convertFromScreen(screenRect), from: nil)
        return .init(accepts: true, hasMarkedText: client.hasMarkedText(), caretX: local.minX,
                     caretY: content.bounds.height - local.maxY, caretWidth: local.width, caretHeight: local.height)
    }

    /// An Edit action (cmux sends Command-C, X, V, A, Z and Shift-Command-Z as these, a helper having no menu bar), as
    /// an app's Edit menu would do it: the first responder up the chain, then the window's delegate, the application
    /// and its delegate, the first that implements the action and does not disable it for now. When none takes it the
    /// helper gets the shortcut as a key, as an app does when its Edit item is disabled or missing: a grid, canvas or
    /// game that reads Command-C or Command-Z in `keyDown` or `performKeyEquivalent` gets it there.
    func edit(_ e: RemoteLayerMessage.Edit) {
        let action = e.action.hasSuffix(":") ? e.action : e.action + ":"
        // crash-allow: an edit action (copy:, paste:...): only a responder that implements it is sent it
        let selector = NSSelectorFromString(action)
        if let target = editTarget(for: selector) {
            _ = target.perform(selector, with: nil)
            return
        }
        guard let shortcut = Self.shortcut(for: action) else { return }
        let modifiers: NSEvent.ModifierFlags = shortcut.shift ? [.command, .shift] : .command
        key(.init(seq: e.seq, kind: .down, keyCode: shortcut.keyCode, characters: shortcut.character,
                  charactersIgnoringModifiers: shortcut.character, modifiers: modifiers.rawValue))
    }

    /// What an Edit menu item for `selector` would send to now: the first object along the chain that implements it,
    /// if its validation (`validateMenuItem`, else `validateUserInterfaceItem`) leaves the item enabled. NSWindow
    /// implements `undo:` and `redo:` for its undo manager, so without the validation Command-Z would always stop
    /// there, with nothing to undo, and never reach a view that keeps its own undo.
    func editTarget(for selector: Selector) -> NSObject? {
        var chain: [NSObject] = []
        let window = keyWindow
        var responder = window.firstResponder
        while let next = responder {
            chain.append(next)
            responder = next.nextResponder
        }
        if let delegate = window.delegate as? NSObject { chain.append(delegate) }
        if let app = NSApp as NSApplication? {
            chain.append(app)
            if let delegate = app.delegate as? NSObject { chain.append(delegate) }
        }
        let item = NSMenuItem(title: "", action: selector, keyEquivalent: "")
        guard let target = chain.first(where: { $0.responds(to: selector) }) else { return nil }
        if let validating = target as? any NSMenuItemValidation { return validating.validateMenuItem(item) ? target : nil }
        if let validating = target as? any NSUserInterfaceValidations { return validating.validateUserInterfaceItem(item) ? target : nil }
        return target
    }

    /// The shortcut every Mac app gives an Edit action (ANSI key code, its character, Shift held).
    static func shortcut(for action: String) -> (keyCode: UInt16, character: String, shift: Bool)? {
        switch action {
        case "copy:": (8, "c", false)
        case "cut:": (7, "x", false)
        case "paste:": (9, "v", false)
        case "selectAll:": (0, "a", false)
        case "undo:": (6, "z", false)
        case "redo:": (6, "Z", true)
        default: nil
        }
    }
}

/// A trackpad gesture event: AppKit has no public initializer for magnify, rotate, swipe, smart magnify or pressure
/// events, so the helper's views get this subclass carrying cmux's values.
final class RemoteLayerGestureEvent: NSEvent {
    private let gesture: RemoteLayerMessage.Gesture
    private let point: NSPoint
    private let time: TimeInterval
    private weak var target: NSWindow?

    private let number: Int

    init(_ gesture: RemoteLayerMessage.Gesture, at point: NSPoint, in window: NSWindow, number: Int, timestamp: TimeInterval) {
        self.gesture = gesture
        self.number = number
        self.point = point
        time = timestamp
        target = window
        super.init()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var type: NSEvent.EventType {
        switch gesture.kind {
        case .magnify: .magnify
        case .rotate: .rotate
        case .swipe: .swipe
        case .smartMagnify: .smartMagnify
        case .pressure: .pressure
        }
    }

    override var locationInWindow: NSPoint { point }
    override var window: NSWindow? { target }
    override var windowNumber: Int { number }
    override var modifierFlags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: gesture.modifiers) }
    override var timestamp: TimeInterval { time }
    override var phase: NSEvent.Phase { NSEvent.Phase(rawValue: gesture.phase) }
    override var magnification: CGFloat { gesture.magnification }
    override var rotation: Float { Float(gesture.rotation) }
    override var deltaX: CGFloat { gesture.dx }
    override var deltaY: CGFloat { gesture.dy }
    override var pressure: Float { Float(gesture.pressure) }
    override var stage: Int { gesture.stage }
    override var stageTransition: CGFloat { 0 }
    override var pressureBehavior: NSEvent.PressureBehavior { .primaryDefault }
}
