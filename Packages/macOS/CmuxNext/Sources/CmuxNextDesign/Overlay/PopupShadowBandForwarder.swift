import AppKit

/// A floating panel whose visible card occupies a smaller rect inside a transparent shadow band
/// (``PopupHostView`` panels and ``CmuxFloatingDialogPanel``).
@MainActor
protocol PopupCardBoundedWindow: NSWindow {
    var popupCardBoundsOnScreen: CGRect? { get }
}

extension NSWindow {
    /// Whether this window wraps its card inside a transparent shadow band.
    @MainActor
    var hasPopupShadowBand: Bool {
        if contentView is PopupHostView { return true }
        return (self as? any PopupCardBoundedWindow)?.popupCardBoundsOnScreen != nil
    }

    /// The card's frame on screen for a popup window with a transparent shadow band, else the
    /// window's own frame.
    @MainActor
    var popupCardFrame: CGRect {
        if let bounded = self as? any PopupCardBoundedWindow, let card = bounded.popupCardBoundsOnScreen {
            return card
        }
        guard let host = contentView as? PopupHostView else { return frame }
        let rect = host.card.frame
        if !rect.isEmpty { return convertToScreen(host.convert(rect, to: nil)) }
        let resting = host.restingCardRect
        if resting.width > 0, resting.height > 0 { return convertToScreen(host.convert(resting, to: nil)) }
        return PopupStyle.standard.cardFrame(inWindow: frame)
    }

    /// Whether a mouse event's screen point lands inside this window's ``popupCardFrame``.
    @MainActor
    func containsPopupCardClick(_ event: NSEvent) -> Bool {
        guard let source = event.window else { return false }
        return popupCardFrame.contains(source.convertPoint(toScreen: event.locationInWindow))
    }

    /// The app window directly beneath `self` at `screenPoint`, for clicks that hit this popup's
    /// transparent shadow band rather than its card. Returns `nil` when another app's window or the
    /// desktop sits directly beneath the band.
    @MainActor
    func windowBelowPopupShadowBand(at screenPoint: CGPoint) -> NSWindow? {
        // When a synchronous dismiss already ordered `self` out (`windowNumber <= 0` or hidden),
        // pass 0 so WindowServer returns the topmost visible window now exposed at `screenPoint`.
        let belowID = (isVisible && windowNumber > 0) ? windowNumber : 0
        let belowNumber = NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: belowID)
        if belowNumber > 0 {
            let target = NSApp.window(withWindowNumber: belowNumber)
            return target !== self ? target : nil
        }
        // Headless or offscreen test windows may not be registered with WindowServer.
        if let parent, parent.isVisible, parent.frame.contains(screenPoint) { return parent }
        return nil
    }

    /// Walks down the window stack past any overlapping popup shadow bands from `self` at `event`'s
    /// screen point and returns the retargeted event together with the resolved app window.
    /// Returns `nil` when `event` is already inside a card or normal window, or when no app window
    /// sits beneath the band.
    @MainActor
    func retargetedPastPopupShadowBandWithTarget(_ event: NSEvent) -> (event: NSEvent, target: NSWindow)? {
        guard hasPopupShadowBand else { return nil }
        let screenPoint = convertPoint(toScreen: event.locationInWindow)
        guard !popupCardFrame.contains(screenPoint) else { return nil }
        var visited: Set<ObjectIdentifier> = [ObjectIdentifier(self)]
        var current = windowBelowPopupShadowBand(at: screenPoint)
        while let candidate = current, visited.insert(ObjectIdentifier(candidate)).inserted {
            if !candidate.hasPopupShadowBand || candidate.popupCardFrame.contains(screenPoint) {
                guard let relocated = event.retargeted(to: candidate, screenPoint: screenPoint) else { return nil }
                return (relocated, candidate)
            }
            current = candidate.windowBelowPopupShadowBand(at: screenPoint)
        }
        return nil
    }

    /// Retargeted event past `self`'s shadow band (see ``retargetedPastPopupShadowBandWithTarget(_:)``).
    @MainActor
    func retargetedPastPopupShadowBand(_ event: NSEvent) -> NSEvent? {
        retargetedPastPopupShadowBandWithTarget(event)?.event
    }
}

extension NSEvent {
    /// Copies this mouse or scroll event into `target`'s window coordinates for `screenPoint`.
    @MainActor
    func retargeted(to target: NSWindow, screenPoint: CGPoint) -> NSEvent? {
        if type == .scrollWheel {
            guard target.windowNumber > 0, let copy = cgEvent?.copy() else { return nil }
            copy.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(target.windowNumber))
            copy.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(target.windowNumber))
            return NSEvent(cgEvent: copy)
        }
        return NSEvent.mouseEvent(
            with: type,
            location: target.convertPoint(fromScreen: screenPoint),
            modifierFlags: modifierFlags,
            timestamp: timestamp,
            windowNumber: target.windowNumber,
            context: nil,
            eventNumber: eventNumber,
            clickCount: clickCount,
            pressure: pressure
        )
    }

    /// Retargets this mouse event past any popup shadow band it landed in, or `nil` if it landed on
    /// a card, a normal window, or outside the app.
    @MainActor
    func retargetedPastPopupShadowBand() -> NSEvent? {
        window?.retargetedPastPopupShadowBand(self)
    }
}

/// Fallback click and scroll forwarder for events that WindowServer delivers to a popup's
/// transparent shadow band (outside ``NSWindow/popupCardFrame``), e.g., zero-move clicks or
/// background/headless delivery where ``PopupShadowBandMouseRouter`` did not flip
/// `ignoresMouseEvents` beforehand.
@MainActor
final class PopupShadowBandForwarder {
    private enum ButtonFamily: Equatable { case left, right, other }

    private weak var targetWindow: NSWindow?
    private var trackedButton: ButtonFamily?

    /// Returns `true` when `event` belonged to `panel`'s shadow band (and was forwarded or dropped),
    /// `false` when `panel` should handle `event` itself.
    func forwardIfInShadowBand(_ event: NSEvent, from panel: NSWindow) -> Bool {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            targetWindow = nil
            trackedButton = nil
            let screenPoint = panel.convertPoint(toScreen: event.locationInWindow)
            guard !panel.popupCardFrame.contains(screenPoint) else { return false }
            if let resolved = panel.retargetedPastPopupShadowBandWithTarget(event) {
                targetWindow = resolved.target
                trackedButton = Self.buttonFamily(of: event.type)
                resolved.target.sendEvent(resolved.event)
            }
            return true
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            guard let target = targetWindow, trackedButton == Self.buttonFamily(of: event.type) else { return false }
            let screenPoint = panel.convertPoint(toScreen: event.locationInWindow)
            if let forwarded = event.retargeted(to: target, screenPoint: screenPoint) {
                target.sendEvent(forwarded)
            }
            return true
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            guard let target = targetWindow, trackedButton == Self.buttonFamily(of: event.type) else { return false }
            targetWindow = nil
            trackedButton = nil
            let screenPoint = panel.convertPoint(toScreen: event.locationInWindow)
            if let forwarded = event.retargeted(to: target, screenPoint: screenPoint) {
                target.sendEvent(forwarded)
            }
            return true
        case .scrollWheel:
            let screenPoint = panel.convertPoint(toScreen: event.locationInWindow)
            guard !panel.popupCardFrame.contains(screenPoint) else { return false }
            if let resolved = panel.retargetedPastPopupShadowBandWithTarget(event) {
                resolved.target.sendEvent(resolved.event)
            }
            return true
        default:
            return false
        }
    }

    private static func buttonFamily(of type: NSEvent.EventType) -> ButtonFamily? {
        switch type {
        case .leftMouseDown, .leftMouseDragged, .leftMouseUp: .left
        case .rightMouseDown, .rightMouseDragged, .rightMouseUp: .right
        case .otherMouseDown, .otherMouseDragged, .otherMouseUp: .other
        default: nil
        }
    }
}

/// Keeps a popup panel click-through (`ignoresMouseEvents = true`) while the pointer sits in its
/// transparent shadow band over an app window underneath, so `NSButton` tracking loops, parent menu
/// hover tracking, and scrolling work natively without event forwarding. Over the card—or over the
/// desktop/outside the shadow band—the panel stays interactive so overhanging cards receive hover
/// and clicks immediately.
@MainActor
final class PopupShadowBandMouseRouter {
    private weak var panel: NSWindow?
    private weak var ownerWindow: NSWindow?
    private var savedPanelMoved = false
    private var savedOwnerMoved = false
    private var monitor: Any?

    func start(panel: NSWindow, ownerWindow: NSWindow) {
        stop()
        guard panel.hasPopupShadowBand else { return }
        self.panel = panel
        self.ownerWindow = ownerWindow
        savedPanelMoved = panel.acceptsMouseMovedEvents
        savedOwnerMoved = ownerWindow.acceptsMouseMovedEvents
        panel.acceptsMouseMovedEvents = true
        ownerWindow.acceptsMouseMovedEvents = true
        route(at: NSEvent.mouseLocation)
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .mouseEntered, .mouseExited]
        ) { [weak self] event in
            self?.route(at: NSEvent.mouseLocation)
            return event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let panel { panel.acceptsMouseMovedEvents = savedPanelMoved }
        if let ownerWindow { ownerWindow.acceptsMouseMovedEvents = savedOwnerMoved }
        panel = nil
        ownerWindow = nil
    }

    func route(at screenPoint: CGPoint) {
        guard let panel, panel.isVisible, panel.hasPopupShadowBand else { return }
        let onCard = panel.popupCardFrame.contains(screenPoint)
        let overBandOfAppWindow = !onCard
            && panel.frame.contains(screenPoint)
            && panel.windowBelowPopupShadowBand(at: screenPoint) != nil
        if panel.ignoresMouseEvents != overBandOfAppWindow {
            panel.ignoresMouseEvents = overBandOfAppWindow
        }
    }

    /// Safety net when a click jumps straight into `panel`'s card without a prior `mouseMoved`
    /// while `panel.ignoresMouseEvents` was `true`.
    func takeCardClickFromBelow(_ event: NSEvent) -> Bool {
        guard let panel, panel.ignoresMouseEvents, panel.isVisible, panel.hasPopupShadowBand,
              let source = event.window, source !== panel else { return false }
        let screenPoint = source.convertPoint(toScreen: event.locationInWindow)
        guard panel.popupCardFrame.contains(screenPoint) else { return false }
        // Do not steal a click already aimed at a higher popup window's card (e.g. a submenu).
        if source.hasPopupShadowBand, source.popupCardFrame.contains(screenPoint) { return false }
        panel.ignoresMouseEvents = false
        if let forwarded = event.retargeted(to: panel, screenPoint: screenPoint) {
            panel.sendEvent(forwarded)
        }
        return true
    }
}
