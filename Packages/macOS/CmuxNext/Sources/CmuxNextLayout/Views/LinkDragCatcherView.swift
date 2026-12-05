import AppKit

/// The layout's catcher of Shift link drags (``LayoutRootView`` link Shift drag): a view over the panes, registered for
/// links and text, that takes a link drag where Shift opens a layout target and hands every other drag, call by call,
/// to the view below it that takes the drag's types (a page, a terminal), or to the layout root.
///
/// AppKit picks a drag's destination from the views registered for its types, not from their hit test: the
/// 2026-12-04 live run on cmux-lawrence-2 saw a page under the catcher get `dragstart` and `dragend` only, no
/// `dragover`, while the catcher's hit test answered nil. Classic's file drop overlay works the same way
/// (`FileDropOverlayView`: registered, on top, forwarding the drag to the web view or terminal under the pointer).
final class LinkDragCatcherView: NSView {
    weak var root: LayoutRootView?
    /// The view below that has the drag now (it got `draggingEntered`); nil while the root has it (`rootHas`) or nobody.
    private weak var below: NSView?
    private var rootHas = false
    /// The drag's payload, read from its own pasteboard once per drag.
    private var payload: (sequence: Int, link: URL?)?
    /// Set while this view looks for the view below: its hit test answers nil then.
    private var looking = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        registerForDraggedTypes([.URL, .string])
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// `point` is in the root's coordinates (the catcher covers it at its origin).
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !looking, let root, !isHidden, frame.contains(point), root.linkShiftTakes(at: point) else { return nil }
        return self
    }

    /// The link `info` carries (``LinkDragPayload``: a page's own data, an image or plain text is not one).
    func link(of info: any NSDraggingInfo) -> URL? {
        if let payload, payload.sequence == info.draggingSequenceNumber { return payload.link }
        let link = LinkDragPayload(board: info.draggingPasteboard).link
        payload = (info.draggingSequenceNumber, link)
        return link
    }

    /// Who gets this drag call: nil for the root (a tab drag, a Shift target, nothing below takes it), else the view
    /// below that takes the drag's types.
    private func route(_ info: any NSDraggingInfo) -> NSView? {
        guard let root else { return nil }
        let types = Set(info.draggingPasteboard.types ?? [])
        if types.contains(LayoutTabDrag.pasteboardType) { return nil }
        let local = root.convert(info.draggingLocation, from: nil)
        if let link = link(of: info) {
            if root.linkShiftTakes(at: local, link: link) { return nil }
        } else {
            root.endLinkDragHint("not a link")
        }
        looking = true
        defer { looking = false }
        var view = root.hitTest(root.superview.map { $0.convert(info.draggingLocation, from: nil) } ?? local)
        while let current = view, current !== root {
            if current !== self, !Set(current.registeredDraggedTypes).isDisjoint(with: types) { return current }
            view = current.superview
        }
        return nil
    }

    /// Whether `view` implements `selector`: the drag destination calls are optional (`draggingEnded`,
    /// `concludeDragOperation` and the rest), and an unrecognized one would throw inside AppKit's drag loop. With these
    /// checks the 2026-12-04 live run passed; without them a drop through the catcher left the page's drag unended.
    private static func can(_ view: NSView, _ selector: Selector) -> Bool { view.responds(to: selector) }

    private func exit(_ view: NSView?, _ info: (any NSDraggingInfo)?) {
        guard let view, Self.can(view, #selector(NSDraggingDestination.draggingExited(_:))) else { return }
        view.draggingExited(info)
    }

    private func update(_ info: any NSDraggingInfo) -> NSDragOperation {
        guard let root else { return [] }
        if let next = route(info) {
            if rootHas { root.draggingExited(info); rootHas = false }
            if next === below {
                return Self.can(next, #selector(NSDraggingDestination.draggingUpdated(_:))) ? next.draggingUpdated(info) : []
            }
            exit(below, info)
            below = next
            return Self.can(next, #selector(NSDraggingDestination.draggingEntered(_:))) ? next.draggingEntered(info) : []
        }
        if let below { exit(below, info); self.below = nil }
        if rootHas { return root.draggingUpdated(info) }
        rootHas = true
        return root.draggingEntered(info)
    }

    private func reset() {
        below = nil
        rootHas = false
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        reset()
        return update(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { update(sender) }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        if let below { exit(below, sender) } else if rootHas { root?.draggingExited(sender) }
        reset()
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let below, Self.can(below, #selector(NSDraggingDestination.prepareForDragOperation(_:))) else { return true }
        return below.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if let below {
            return Self.can(below, #selector(NSDraggingDestination.performDragOperation(_:))) && below.performDragOperation(sender)
        }
        return root?.performDragOperation(sender) ?? false
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {
        if let below {
            if Self.can(below, #selector(NSDraggingDestination.concludeDragOperation(_:))) { below.concludeDragOperation(sender) }
        } else {
            root?.concludeDragOperation(sender)
        }
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        if let below, Self.can(below, #selector(NSDraggingDestination.draggingEnded(_:))) { below.draggingEnded(sender) }
        root?.draggingEnded(sender)
        reset()
        payload = nil
    }
}
