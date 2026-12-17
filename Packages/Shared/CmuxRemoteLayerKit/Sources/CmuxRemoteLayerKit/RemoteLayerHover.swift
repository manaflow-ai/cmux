import AppKit
import CmuxRemoteLayerWire

/// Hover in the helper's window, driven by cmux's pointer instead of the window server's (which never enters the
/// helper's window): the tracking areas under the pointer get `mouseEntered`, `mouseMoved` and `mouseExited`, and the
/// cursor the view under it asks for (`cursorUpdate`, its cursor rects, or a text view's I-beam) goes to cmux.
@MainActor
final class RemoteLayerHover {
    private let window: NSWindow
    /// Tracking areas the pointer is inside now, by identity, with their view.
    private var inside: [ObjectIdentifier: (area: NSTrackingArea, view: NSView)] = [:]
    private var lastPoint: NSPoint?
    /// The cursor the pane shows now; set by the views (`NSCursor.set()` is caught in ``RemoteLayerCursorCapture``).
    var onCursor: ((RemoteLayerMessage.Cursor) -> Void)?
    /// The cursor the helper's views set last.
    private let cursors = RemoteLayerCursorCapture.shared

    /// Views asked for their tracking areas since the window last changed size (weak: a freed view drops out, and
    /// a new view is never taken for an old one).
    private let refreshed = NSHashTable<NSView>.weakObjects()

    init(window: NSWindow) {
        self.window = window
    }

    /// AppKit is in a tracking loop (a menu the helper opened). The loop has the pointer, as in an app: the window's
    /// tracking areas neither enter nor exit and its cursor stays, until the loop ends; then they catch up to where the
    /// pointer went meanwhile (2026-12-11: with the sample's popup menu open, a move lit its hover zone).
    var frozen = false {
        didSet {
            guard oldValue, !frozen, let pending = held else { return }
            held = nil
            let timestamp = ProcessInfo.processInfo.systemUptime
            switch pending {
            case .moved(let point, let flags): moved(to: point, flags: flags, timestamp: timestamp)
            case .exited(let flags): exited(flags: flags, timestamp: timestamp)
            }
        }
    }

    /// The pointer's last move or exit while ``frozen``.
    private enum Held {
        case moved(NSPoint, NSEvent.ModifierFlags)
        case exited(NSEvent.ModifierFlags)
    }

    private var held: Held?

    /// AppKit asks views for their tracking areas (`updateTrackingAreas`) only in windows the real pointer can reach,
    /// and the helper's window never is under it, so the hover asks them: every view when the window's size changes
    /// (`all`), else each view it has not asked yet (one added since).
    func refreshTrackingAreas(all: Bool) {
        guard let content = window.contentView else { return }
        if all {
            refreshed.removeAllObjects()
            // Views build their areas from their frames, which a resize sets in the next layout pass: lay out first.
            content.layoutSubtreeIfNeeded()
        }
        func visit(_ view: NSView) {
            if !refreshed.contains(view) {
                refreshed.add(view)
                view.updateTrackingAreas()
            }
            view.subviews.forEach(visit)
        }
        visit(content)
    }

    func moved(to point: NSPoint, flags: NSEvent.ModifierFlags, timestamp: TimeInterval) {
        if frozen {
            held = .moved(point, flags)
            return
        }
        lastPoint = point
        let cursorBefore = cursors.serial
        guard let content = window.contentView else { return }
        refreshTrackingAreas(all: false)
        var now: [ObjectIdentifier: (area: NSTrackingArea, view: NSView)] = [:]
        Self.collect(in: content, at: point, into: &now)
        for (id, entry) in inside where now[id] == nil {
            send(.mouseExited, to: entry, at: point, flags: flags, timestamp: timestamp)
        }
        for (id, entry) in now where inside[id] == nil {
            send(.mouseEntered, to: entry, at: point, flags: flags, timestamp: timestamp)
            if entry.area.options.contains(.cursorUpdate) { send(.cursorUpdate, to: entry, at: point, flags: flags, timestamp: timestamp) }
        }
        inside = now
        if let event = Self.event(.mouseMoved, at: point, flags: flags, timestamp: timestamp, window: window) {
            // mouseMoved: the view under the pointer, as AppKit sends it to the first responder chain of a key window.
            let target = content.hitTest(content.superview?.convert(point, from: nil) ?? point) ?? content
            if now.values.contains(where: { $0.area.options.contains(.mouseMoved) }) || window.acceptsMouseMovedEvents {
                target.mouseMoved(with: event)
            }
        }
        updateCursor(at: point, setSince: cursors.serial != cursorBefore)
    }

    func exited(flags: NSEvent.ModifierFlags, timestamp: TimeInterval) {
        if frozen {
            held = .exited(flags)
            return
        }
        let point = lastPoint ?? .zero
        for entry in inside.values { send(.mouseExited, to: entry, at: point, flags: flags, timestamp: timestamp) }
        inside = [:]
        lastPoint = nil
    }

    /// The pointer's view asked for a cursor (from `cursorUpdate`), else its cursor rects', else the arrow.
    private func updateCursor(at point: NSPoint, setSince: Bool) {
        // Inside an area that sets its cursor on entry, the cursor it set stands until the pointer leaves it.
        if !setSince, inside.values.contains(where: { $0.area.options.contains(.cursorUpdate) }) { return }
        guard let content = window.contentView else { return }
        let view = content.hitTest(content.superview?.convert(point, from: nil) ?? point)
        var cursor: NSCursor?
        if let view {
            // A view that tracks cursor updates sets its own (above). Text views set the I-beam that way too.
            if setSince { cursor = cursors.last }
            if cursor == nil, view is NSTextView || (view as? NSTextField)?.isEditable == true { cursor = .iBeam }
            if cursor == nil, let control = view as? NSControl, control.isEnabled, view is NSButton { cursor = .arrow }
        }
        report(cursor ?? .arrow)
    }

    private var lastReported: String?

    /// The pointer came to this window from another of the helper's (the pane's view, a popover over it): the cursor
    /// cmux shows is that window's, so this one's next is sent even when it equals the last one sent from here.
    func forgetCursor() {
        lastReported = nil
    }

    func report(_ cursor: NSCursor) {
        let message = RemoteLayerCursorCapture.message(for: cursor)
        guard message.name != lastReported || message.name == RemoteLayerCursorName.custom.rawValue else { return }
        lastReported = message.name
        onCursor?(message)
    }

    private func send(_ type: NSEvent.EventType, to entry: (area: NSTrackingArea, view: NSView), at point: NSPoint,
                      flags: NSEvent.ModifierFlags, timestamp: TimeInterval) {
        guard let event = NSEvent.enterExitEvent(with: type, location: point, modifierFlags: flags, timestamp: timestamp,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                 trackingNumber: 0, userData: nil) else { return }
        let owner = (entry.area.owner as? NSResponder) ?? entry.view
        switch type {
        case .mouseEntered: owner.mouseEntered(with: TrackingEvent(event, area: entry.area))
        case .mouseExited: owner.mouseExited(with: TrackingEvent(event, area: entry.area))
        case .cursorUpdate: owner.cursorUpdate(with: TrackingEvent(event, area: entry.area))
        default: break
        }
    }

    private static func event(_ type: NSEvent.EventType, at point: NSPoint, flags: NSEvent.ModifierFlags, timestamp: TimeInterval,
                              window: NSWindow) -> NSEvent? {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: timestamp, windowNumber: window.windowNumber,
                           context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
    }

    /// The tracking areas of `view` and its visible subviews that contain `point` (window coordinates).
    private static func collect(in view: NSView, at point: NSPoint, into result: inout [ObjectIdentifier: (area: NSTrackingArea, view: NSView)]) {
        guard !view.isHiddenOrHasHiddenAncestor else { return }
        let local = view.convert(point, from: nil)
        for area in view.trackingAreas {
            let rect = area.options.contains(.inVisibleRect) ? visibleArea(of: view) : area.rect
            if rect.contains(local) { result[ObjectIdentifier(area)] = (area, view) }
        }
        for subview in view.subviews { collect(in: subview, at: point, into: &result) }
    }

    /// The part of `view` an `.inVisibleRect` area covers: its visible rect within its bounds. Since macOS 14 a view
    /// does not clip to its bounds unless asked (`clipsToBounds`), and its `visibleRect` reaches past them to what its
    /// ancestors show; taken alone, a hover area covered the whole window, so one view under every point of the pane
    /// stayed entered and kept its cursor (2026-12-11: the sample's hover zone lit up over the gesture canvas, and the
    /// text views never got their I-beam).
    static func visibleArea(of view: NSView) -> NSRect {
        view.visibleRect.intersection(view.bounds)
    }
}

/// An enter, exit or cursor-update event naming the tracking area it is for (`NSEvent.trackingArea`).
private final class TrackingEvent: NSEvent {
    private let base: NSEvent
    private let area: NSTrackingArea

    init(_ base: NSEvent, area: NSTrackingArea) {
        self.base = base
        self.area = area
        super.init()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var type: NSEvent.EventType { base.type }
    override var trackingArea: NSTrackingArea? { area }
    override var userData: UnsafeMutableRawPointer? { nil }
    override var locationInWindow: NSPoint { base.locationInWindow }
    override var window: NSWindow? { base.window }
    override var windowNumber: Int { base.windowNumber }
    override var modifierFlags: NSEvent.ModifierFlags { base.modifierFlags }
    override var timestamp: TimeInterval { base.timestamp }
}

/// Which cursor the helper's views set last: `NSCursor.set()` is swizzled to record it, since the helper's window is
/// never under the real pointer and a set cursor would otherwise change nothing anyone sees. One capture for the
/// process: the pane's window and each popover, sheet or alert over it has a hover of its own, and they share it.
@MainActor
final class RemoteLayerCursorCapture {
    static let shared = RemoteLayerCursorCapture()

    weak var last: NSCursor?
    /// Counts `set()` calls, so a hover can tell whether its events set a cursor.
    private(set) var serial = 0

    private init() {
        guard let original = class_getInstanceMethod(NSCursor.self, #selector(NSCursor.set)) else { return }
        typealias SetFunction = @convention(c) (NSCursor, Selector) -> Void
        let originalImplementation = unsafeBitCast(method_getImplementation(original), to: SetFunction.self)
        let block: @convention(block) (NSCursor) -> Void = { [weak self] cursor in
            originalImplementation(cursor, #selector(NSCursor.set))
            guard Thread.isMainThread else { return }
            // main-proof: checked on the line above (AppKit sets cursors on the main thread; another thread is ignored)
            MainActor.assumeIsolated {
                self?.last = cursor
                self?.serial &+= 1
            }
        }
        method_setImplementation(original, imp_implementationWithBlock(block))
    }

    private static let named: [(NSCursor, RemoteLayerCursorName)] = [
        (.arrow, .arrow), (.iBeam, .iBeam), (.pointingHand, .pointingHand), (.openHand, .openHand), (.closedHand, .closedHand),
        (.crosshair, .crosshair), (.resizeLeftRight, .resizeLeftRight), (.resizeUpDown, .resizeUpDown),
        (.operationNotAllowed, .operationNotAllowed), (.dragCopy, .dragCopy), (.dragLink, .dragLink),
        (.contextualMenu, .contextualMenu), (.iBeamCursorForVerticalLayout, .iBeamVertical), (.disappearingItem, .disappearingItem),
    ]

    static func message(for cursor: NSCursor) -> RemoteLayerMessage.Cursor {
        if let name = named.first(where: { $0.0 == cursor })?.1 { return .init(name: name.rawValue) }
        guard let tiff = cursor.image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        else { return .init(name: RemoteLayerCursorName.arrow.rawValue) }
        return .init(name: RemoteLayerCursorName.custom.rawValue, png: png.base64EncodedString(), hotX: cursor.hotSpot.x, hotY: cursor.hotSpot.y)
    }
}
