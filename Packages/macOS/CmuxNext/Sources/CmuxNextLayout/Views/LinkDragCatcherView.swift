import AppKit

/// The layout's catcher of Shift link drags (``LayoutRootView`` link Shift drag): a view over the panes, registered for
/// links and text, that takes a drag only where Shift opens a layout target, and answers no other hit test.
///
/// AppKit looks for a drag's destination among the views registered for its types, the deepest first, and asks only
/// those for their hit test: the live check on cmux-lawrence-2 (2026-12-03) saw no hit test of the layout root while a
/// link dragged over a terminal, which takes links itself. Classic's file drop overlay is the same kind of view
/// (`FileDropOverlayView`: registered, on top, a hit test only during a drag). Its drag calls go to the layout root.
final class LinkDragCatcherView: NSView {
    weak var root: LayoutRootView?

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
        guard let root, !isHidden, frame.contains(point), root.linkShiftTakes(at: point) else { return nil }
        return self
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { root?.draggingEntered(sender) ?? [] }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { root?.draggingUpdated(sender) ?? [] }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { root?.draggingExited(sender) }
    override func draggingEnded(_ sender: any NSDraggingInfo) { root?.draggingEnded(sender) }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { root?.performDragOperation(sender) ?? false }
    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) { root?.concludeDragOperation(sender) }
}
