import AppKit
import CmuxRemoteLayerWire

/// The helper's accessibility tree as plain nodes for cmux, which mirrors them as the pane's accessibility children
/// (VoiceOver reads and acts on them in cmux's window), and the actions cmux sends back on them.
@MainActor
final class RemoteLayerAccessibility {
    static let maxNodes = 2_000
    private let window: NSWindow
    /// The element behind each node id of the last tree sent.
    private var elements: [Int: NSObject] = [:]
    private var lastTree: [RemoteLayerMessage.AccessibilityNode] = []

    init(window: NSWindow) {
        self.window = window
    }

    /// The tree now, or nil when it equals the last one sent.
    func treeIfChanged() -> [RemoteLayerMessage.AccessibilityNode]? {
        let tree = snapshot()
        guard tree != lastTree else { return nil }
        lastTree = tree
        return tree
    }

    func snapshot() -> [RemoteLayerMessage.AccessibilityNode] {
        guard let content = window.contentView else { return [] }
        var nodes: [RemoteLayerMessage.AccessibilityNode] = []
        var elements: [Int: NSObject] = [:]
        let origin = window.convertToScreen(content.convert(content.bounds, to: nil))
        func visit(_ element: NSObject, parent: Int) {
            guard nodes.count < Self.maxNodes else { return }
            let ax = element as? any NSAccessibilityProtocol
            let ignored = (element as? NSView)?.isHiddenOrHasHiddenAncestor == true || ax?.isAccessibilityElement() == false
            var id = parent
            if !ignored, let ax {
                id = nodes.count
                let frame = ax.accessibilityFrame()
                var actions: [RemoteLayerMessage.AccessibilityVerb] = []
                if element.responds(to: #selector(NSAccessibilityButton.accessibilityPerformPress)) { actions.append(.press) }
                if element.responds(to: #selector(NSAccessibilityStepper.accessibilityPerformIncrement)) { actions += [.increment, .decrement] }
                if element is NSView, (element as? NSView)?.acceptsFirstResponder == true { actions.append(.focus) }
                nodes.append(.init(id: id, parent: parent, role: ax.accessibilityRole()?.rawValue ?? "AXUnknown",
                                   subrole: ax.accessibilitySubrole()?.rawValue ?? "", label: Self.label(of: ax),
                                   value: Self.value(of: ax), help: ax.accessibilityHelp() ?? "",
                                   x: frame.minX - origin.minX, y: origin.maxY - frame.maxY, width: frame.width, height: frame.height,
                                   enabled: ax.isAccessibilityEnabled(), focused: ax.isAccessibilityFocused(), actions: actions))
                elements[id] = element
            }
            let children = (ax?.accessibilityChildren() as? [NSObject]) ?? (element as? NSView)?.subviews ?? []
            for child in children { visit(child, parent: id) }
        }
        visit(content, parent: -1)
        self.elements = elements
        return nodes
    }

    private static func label(of ax: any NSAccessibilityProtocol) -> String {
        if let label = ax.accessibilityLabel(), !label.isEmpty { return label }
        if let title = ax.accessibilityTitle(), !title.isEmpty { return title }
        if let placeholder = ax.accessibilityPlaceholderValue(), !placeholder.isEmpty { return placeholder }
        return ""
    }

    private static func value(of ax: any NSAccessibilityProtocol) -> String {
        switch ax.accessibilityValue() {
        case let string as String: string
        case let number as NSNumber: number.stringValue
        case let attributed as NSAttributedString: attributed.string
        default: ""
        }
    }

    func perform(_ action: RemoteLayerMessage.AccessibilityAction) {
        guard let element = elements[action.id] else { return }
        let ax = element as? any NSAccessibilityProtocol
        switch action.verb {
        case .press:
            if let button = element as? NSButton { button.performClick(nil) } else { _ = ax?.accessibilityPerformPress() }
        case .focus:
            if let view = element as? NSView { window.makeFirstResponder(view) } else { ax?.setAccessibilityFocused(true) }
        case .increment:
            _ = ax?.accessibilityPerformIncrement()
        case .decrement:
            _ = ax?.accessibilityPerformDecrement()
        }
    }
}

/// A drag cmux forwards: the helper's view under the point gets `draggingEntered`, `draggingUpdated`, `draggingExited`
/// and `performDragOperation` with this `NSDraggingInfo`, whose pasteboard holds the dragged items.
@MainActor
final class RemoteLayerDragSession: NSObject, @preconcurrency NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    var draggingLocation: NSPoint
    let draggingSourceOperationMask: NSDragOperation
    private weak var targetWindow: NSWindow?
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    let springLoadingHighlight: NSSpringLoadingHighlight = .none
    /// The view that took the drag last.
    weak var destination: NSView?

    init(items: [RemoteLayerMessage.DragItem], location: NSPoint, operations: NSDragOperation, window: NSWindow) {
        draggingPasteboard = NSPasteboard(name: NSPasteboard.Name("cmux.remote-layer.drag.\(UUID().uuidString)"))
        draggingPasteboard.clearContents()
        let item = NSPasteboardItem()
        for entry in items {
            let type = NSPasteboard.PasteboardType(entry.type)
            if let string = entry.string {
                item.setString(string, forType: type)
            } else if let base64 = entry.base64, let data = Data(base64Encoded: base64) {
                item.setData(data, forType: type)
            }
        }
        draggingPasteboard.writeObjects([item])
        draggingLocation = location
        draggingSourceOperationMask = operations
        targetWindow = window
    }

    var draggingDestinationWindow: NSWindow? { targetWindow }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 0 }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {
        var stop = ObjCBool(false)
        for (index, object) in (draggingPasteboard.readObjects(forClasses: classArray, options: searchOptions) ?? []).enumerated() {
            guard let writer = object as? any NSPasteboardWriting else { continue }
            block(NSDraggingItem(pasteboardWriter: writer), index, &stop)
            if stop.boolValue { return }
        }
    }

    func resetSpringLoading() {}

    /// The deepest view under the drag's point registered for one of the pasteboard's types.
    func registeredView(in window: NSWindow) -> NSView? {
        guard let content = window.contentView else { return nil }
        let types = Set(draggingPasteboard.types ?? [])
        var view = content.hitTest(content.superview?.convert(draggingLocation, from: nil) ?? draggingLocation)
        while let candidate = view {
            if !types.isDisjoint(with: candidate.registeredDraggedTypes) { return candidate }
            view = candidate.superview
        }
        return nil
    }
}
