#if DEBUG
import AppKit
import CmuxNextWakeups

extension RemoteLayerPaneView {
    /// One input event through this view's own event methods (`debug.remote_layer` `input`; ``RemoteLayerDebugInput``
    /// lists the events). Nil, or why it could not.
    public func debugInput(_ params: [String: Any]) -> String? { RemoteLayerDebugInput(view: self).send(params) }

    /// The pane's rect on screen, `[x, y, width, height]` in AppKit screen points (bottom-left origin): where a check
    /// crops a recording of the display to the pane.
    var debugScreenRect: [Double] {
        guard let window else { return [] }
        let rect = window.convertToScreen(convert(bounds, to: nil))
        return [rect.minX, rect.minY, rect.width, rect.height]
    }
}

/// A drag of text or a file over the pane.
@MainActor
final class DebugDragInfo: NSObject, @preconcurrency NSDraggingInfo {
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
