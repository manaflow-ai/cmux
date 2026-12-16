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
        func visit(_ object: NSObject, parent: Int) {
            guard nodes.count < Self.maxNodes else { return }
            let element = RemoteLayerAXElement(object)
            let ignored = (object as? NSView)?.isHiddenOrHasHiddenAncestor == true || element?.isElement == false
            var id = parent
            if !ignored, let element {
                id = nodes.count
                let frame = element.frame
                var actions: [RemoteLayerMessage.AccessibilityVerb] = []
                if object.responds(to: #selector(NSAccessibilityButton.accessibilityPerformPress)) { actions.append(.press) }
                if object.responds(to: #selector(NSAccessibilityStepper.accessibilityPerformIncrement)) { actions += [.increment, .decrement] }
                if object is NSView, (object as? NSView)?.acceptsFirstResponder == true { actions.append(.focus) }
                nodes.append(.init(id: id, parent: parent, role: element.role ?? "AXUnknown", subrole: element.subrole ?? "",
                                   label: element.label, value: element.value, help: element.help ?? "",
                                   x: frame.minX - origin.minX, y: origin.maxY - frame.maxY, width: frame.width, height: frame.height,
                                   enabled: element.isEnabled, focused: element.isFocused, actions: actions))
                elements[id] = object
            }
            let children = element?.children ?? (object as? NSView)?.subviews ?? []
            for child in children { visit(child, parent: id) }
        }
        visit(content, parent: -1)
        self.elements = elements
        return nodes
    }

    func perform(_ action: RemoteLayerMessage.AccessibilityAction) {
        guard let object = elements[action.id] else { return }
        switch action.verb {
        case .press:
            if let button = object as? NSButton { button.performClick(nil) } else { RemoteLayerAXElement(object)?.perform(#selector(NSAccessibilityButton.accessibilityPerformPress)) }
        case .focus:
            if let view = object as? NSView { window.makeFirstResponder(view) } else { RemoteLayerAXElement(object)?.focus() }
        case .increment:
            RemoteLayerAXElement(object)?.perform(#selector(NSAccessibilityStepper.accessibilityPerformIncrement))
        case .decrement:
            RemoteLayerAXElement(object)?.perform(#selector(NSAccessibilityStepper.accessibilityPerformDecrement))
        }
    }

    /// Asks AppKit and SwiftUI for their accessibility elements, as an assistive app's `AXEnhancedUserInterface` does
    /// (VoiceOver sets it on the app it reads). Without it an `NSHostingView` has no accessibility children in its own
    /// process: the tree cmux mirrors, and `cmux helper tree` prints, was one empty group for every SwiftUI helper.
    static func enableClientAccessibility(_ app: NSApplication) {
        // crash-allow: NSApplication implements accessibilitySetValue:forAttribute: (AppKit's NSAccessibility methods);
        // asked through the runtime because the Swift name is deprecated. Skipped if it ever goes.
        let setter = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        guard app.responds(to: setter) else { return }
        _ = app.perform(setter, with: NSNumber(value: true), with: "AXEnhancedUserInterface")
    }
}

/// An accessibility element read by its methods. AppKit's views and cells declare `NSAccessibilityProtocol`;
/// SwiftUI's nodes (`SwiftUI.AccessibilityNode`, every SwiftUI control but a text field) implement the same methods
/// without declaring it, so a cast to the protocol missed them all. Those are read by key-value coding of the same
/// methods, each only when the object implements it.
@MainActor
struct RemoteLayerAXElement {
    let object: NSObject
    private let typed: (any NSAccessibilityProtocol)?

    init?(_ object: NSObject) {
        typed = object as? any NSAccessibilityProtocol
        guard typed != nil || object.responds(to: #selector(NSAccessibilityProtocol.accessibilityRole)) else { return nil }
        self.object = object
    }

    /// The method's result, boxed as key-value coding boxes it, or nil when the object does not implement it.
    private func read(_ selector: Selector) -> Any? {
        guard object.responds(to: selector) else { return nil }
        // crash-allow: key-value coding of a getter the object implements (checked just above) does not raise
        return object.value(forKey: NSStringFromSelector(selector))
    }

    var isElement: Bool {
        if let typed { return typed.isAccessibilityElement() }
        return read(#selector(NSAccessibilityProtocol.isAccessibilityElement)) as? Bool ?? false
    }
    var role: String? {
        if let typed { return typed.accessibilityRole()?.rawValue }
        return read(#selector(NSAccessibilityProtocol.accessibilityRole)) as? String
    }
    var subrole: String? {
        if let typed { return typed.accessibilitySubrole()?.rawValue }
        return read(#selector(NSAccessibilityProtocol.accessibilitySubrole)) as? String
    }
    var help: String? {
        if let typed { return typed.accessibilityHelp() }
        return read(#selector(NSAccessibilityProtocol.accessibilityHelp)) as? String
    }
    var frame: NSRect {
        if let typed { return typed.accessibilityFrame() }
        return (read(#selector(NSAccessibilityElementProtocol.accessibilityFrame)) as? NSValue)?.rectValue ?? .zero
    }
    var isEnabled: Bool {
        if let typed { return typed.isAccessibilityEnabled() }
        return read(#selector(NSAccessibilityProtocol.isAccessibilityEnabled)) as? Bool ?? true
    }
    var isFocused: Bool {
        if let typed { return typed.isAccessibilityFocused() }
        return read(#selector(NSAccessibilityProtocol.isAccessibilityFocused)) as? Bool ?? false
    }
    var children: [NSObject]? {
        if let typed { return typed.accessibilityChildren() as? [NSObject] }
        return read(#selector(NSAccessibilityProtocol.accessibilityChildren)) as? [NSObject]
    }

    /// Its label, else its title, else its placeholder.
    var label: String {
        let candidates: [String?] = if let typed {
            [typed.accessibilityLabel(), typed.accessibilityTitle(), typed.accessibilityPlaceholderValue()]
        } else {
            [read(#selector(NSAccessibilityProtocol.accessibilityLabel)) as? String, read(#selector(NSAccessibilityProtocol.accessibilityTitle)) as? String,
             read(#selector(NSAccessibilityProtocol.accessibilityPlaceholderValue)) as? String]
        }
        return candidates.compactMap { $0 }.first { !$0.isEmpty } ?? ""
    }

    var value: String {
        let raw: Any? = if let typed { typed.accessibilityValue() } else { read(#selector(NSAccessibilityProtocol.accessibilityValue)) }
        return switch raw {
        case let string as String: string
        case let number as NSNumber: number.stringValue
        case let attributed as NSAttributedString: attributed.string
        default: ""
        }
    }

    /// Runs an action method (`accessibilityPerformPress` and the like) when the object implements it.
    func perform(_ selector: Selector) {
        guard object.responds(to: selector) else { return }
        _ = object.perform(selector)
    }

    func focus() {
        if let typed {
            typed.setAccessibilityFocused(true)
        } else if object.responds(to: #selector(NSAccessibilityProtocol.setAccessibilityFocused(_:))) {
            // crash-allow: key-value coding of a setter the object implements (checked just above) does not raise
            object.setValue(true, forKey: "accessibilityFocused")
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
