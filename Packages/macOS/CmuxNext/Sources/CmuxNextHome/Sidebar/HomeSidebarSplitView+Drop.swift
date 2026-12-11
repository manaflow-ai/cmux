public import AppKit

/// A file or picture dragged over Home's conversation list goes to the shown conversation, as a drop
/// on its transcript does: the whole Home pane is one drop target (Lawrence 2026-10-20: "I want people
/// to drag images into Chief properly"). The list registers no drag types, so its drags reach this
/// split view; the conversation's own view decides, takes the drop and draws the highlight. The New
/// Message page takes no attachments (its view has no preparer), so it takes no drop.
extension HomeSidebarSplitView {
    /// The split registers the composer's drag types once it is in a window.
    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if registeredDraggedTypes.isEmpty { registerForDraggedTypes(HomeNativeTranscriptView.attachmentDragTypes) }
    }

    /// The shown conversation's view in the chat column: visible and taking attachments. Found once
    /// per drag and kept for its moves (Leo 2026-11-29: "i wonder if similar things happen with drag
    /// and drop attachments. i feel like they do."): AppKit asks `draggingUpdated` on every pointer
    /// move and waits on the main thread for the answer, and each answer walked the column's views.
    private func dropTarget(_ sender: (any NSDraggingInfo)?) -> HomeNativeTranscriptView? {
        let sequence = sender?.draggingSequenceNumber
        if let sequence, sequence == dragTargetSequence {
            guard let view = dragTargetView else { return nil }
            if !view.isHidden, view.canAttach, view.window === window { return view }
        }
        dropTargetWalks += 1
        var found: HomeNativeTranscriptView?
        var stack: [NSView] = [chatColumn.content]
        while let next = stack.popLast() {
            if next.isHidden { continue }
            if let view = next as? HomeNativeTranscriptView { if view.canAttach { found = view; break } else { continue } }
            stack.append(contentsOf: next.subviews)
        }
        dragTargetSequence = sequence
        dragTargetView = found
        return found
    }

    /// The drag is over: the next one finds its target again.
    private func forgetDropTarget() {
        dragTargetSequence = nil
        dragTargetView = nil
    }

    override public func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        forgetDropTarget()
        return dropTarget(sender)?.draggingEntered(sender) ?? []
    }

    override public func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        dropTarget(sender)?.draggingUpdated(sender) ?? []
    }

    // NSView has no `draggingExited:`/`draggingEnded:` of its own: no super call.
    override public func draggingExited(_ sender: (any NSDraggingInfo)?) {
        dropTarget(sender)?.draggingExited(sender)
        forgetDropTarget()
    }

    override public func draggingEnded(_ sender: any NSDraggingInfo) {
        dropTarget(sender)?.draggingEnded(sender)
        forgetDropTarget()
    }

    override public func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        dropTarget(sender)?.performDragOperation(sender) ?? false
    }
}
