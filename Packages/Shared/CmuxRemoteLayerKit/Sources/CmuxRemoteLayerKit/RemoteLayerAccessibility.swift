import AppKit
import CmuxRemoteLayerWire
import UniformTypeIdentifiers

/// The helper's accessibility tree as plain nodes for cmux, which mirrors them as the pane's accessibility children
/// (VoiceOver reads and acts on them in cmux's window), and the actions cmux sends back on them.
@MainActor
final class RemoteLayerAccessibility {
    static let maxNodes = 2_000
    private let window: NSWindow
    /// The element behind each node id of the last snapshot.
    private var elements: [Int: NSObject] = [:]
    /// Each element's id, the same as long as the element is in the tree and never given to another: an assistive app
    /// holds an element while the tree changes, and an id that was a place in the tree pressed whatever moved there.
    /// Keyed by `isEqual`, as AppKit tells an element it makes anew for each question.
    private var ids: [NSObject: Int] = [:]
    private var lastID = 0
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
        var ids: [NSObject: Int] = [:]
        let focused = focusedView
        let origin = window.convertToScreen(content.convert(content.bounds, to: nil))
        func visit(_ object: NSObject, parent: Int) {
            guard nodes.count < Self.maxNodes else { return }
            let element = RemoteLayerAXElement(object)
            // The pane's own view stands for the pane, in this tree and as an element of cmux's.
            let ignored = (object as? NSView)?.isHiddenOrHasHiddenAncestor == true || element?.isElement == false || object is RemoteLayerContentView
            var id = parent
            if !ignored, let element {
                // Two elements equal to each other in one tree still get an id each.
                if ids[object] == nil, let known = self.ids[object] { id = known } else { lastID += 1; id = lastID }
                let frame = Self.finite(element.frame)
                let isFocused = element.isFocused || (focused != nil && element.view === focused)
                var node = RemoteLayerMessage.AccessibilityNode(
                    id: id, parent: parent, role: element.role ?? "AXUnknown", subrole: element.subrole ?? "", label: element.label,
                    help: element.help ?? "", x: frame.minX - origin.minX, y: origin.maxY - frame.maxY, width: frame.width,
                    height: frame.height, enabled: element.isEnabled, focused: isFocused, actions: element.verbs, identifier: element.identifier)
                if !node.isSecure { node.value = element.value }
                nodes.append(node)
                ids[object] = ids[object] ?? id
                elements[id] = object
            }
            let children = element?.children ?? (object as? NSView)?.subviews ?? []
            for child in children { visit(child, parent: id) }
        }
        visit(content, parent: -1)
        self.elements = elements
        self.ids = ids
        return nodes
    }

    /// The view the helper's keys go to: a text field for the field editor typing in it.
    private var focusedView: NSView? {
        if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSView { return field }
        return window.firstResponder as? NSView
    }

    /// `frame`, or an empty one at zero when it is not finite. An element with no frame answers `NSRect.null`, whose
    /// origin is infinite (a lazy SwiftUI list's rows past the ones it shows, the pane app campaign's 22-logtail), and
    /// JSON has no infinity: the whole tree failed to encode, so cmux got `unencodable` and kept a stale tree.
    nonisolated static func finite(_ frame: NSRect) -> NSRect {
        [frame.minX, frame.minY, frame.width, frame.height].allSatisfy(\.isFinite) ? frame : .zero
    }

    /// Runs `action` on the element its id names, if the element is still in the view, enabled and takes the verb: the
    /// view may have changed since the tree cmux acted on, and an element that left it must not fire.
    func perform(_ action: RemoteLayerMessage.AccessibilityAction) {
        guard action.verb == .press || action.verb == .showMenu else { return performNow(action) }
        // These can open a menu, which runs the main run loop until it closes. Inside the channel's main queue block no
        // other message (the ack, the keys that drive the menu) would run until then; a run loop block lets them. The
        // element is looked up in the block: an action that came just before may have taken it out of the view.
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            // main-proof: blocks performed on RunLoop.main run on the main thread
            MainActor.assumeIsolated { self?.performNow(action) }
        }
    }

    private func performNow(_ action: RemoteLayerMessage.AccessibilityAction) {
        guard let node = snapshot().first(where: { $0.id == action.id }), node.enabled, node.takes(action.verb),
              let element = elements[action.id].flatMap(RemoteLayerAXElement.init) else { return }
        element.perform(action.verb, value: action.value, in: window)
    }

    /// Asks AppKit and SwiftUI for their accessibility elements, as an assistive app's `AXEnhancedUserInterface` does
    /// (VoiceOver sets it on the app it reads). Without it an `NSHostingView` has no accessibility children in its own
    /// process: the tree cmux mirrors, and `cmux helper tree` prints, was one empty group for every SwiftUI helper.
    static func enableClientAccessibility(_ app: NSApplication) {
        // Asked through the runtime because the Swift name is deprecated. Skipped if it ever goes.
        let setter = #selector(RemoteLayerAttributeMethods.setAttribute(_:named:))
        guard app.responds(to: setter) else { return }
        _ = app.perform(setter, with: NSNumber(value: true), with: "AXEnhancedUserInterface")
    }
}

/// AppKit's older accessibility methods on `NSObject`, declared so their selectors come from `#selector`. Nothing
/// conforms: a caller asks `responds(to:)` first.
@objc protocol RemoteLayerAttributeMethods {
    @objc(accessibilityAttributeNames) func attributeNames() -> [String]
    @objc(accessibilityAttributeValue:) func attributeValue(_ name: String) -> Any?
    @objc(accessibilityParameterizedAttributeNames) func parameterizedAttributeNames() -> [String]
    @objc(accessibilityAttributeValue:forParameter:) func attributeValue(_ name: String, for parameter: Any?) -> Any?
    @objc(accessibilitySetValue:forAttribute:) func setAttribute(_ value: Any?, named name: String)
    @objc(accessibilityIsIgnored) func isIgnored() -> Bool
    @objc(accessibilityActionNames) func actionNames() -> [String]
    @objc(accessibilityPerformAction:) func performAction(_ name: String)
}

/// An accessibility element read by its methods. AppKit's views and cells declare `NSAccessibilityProtocol`;
/// SwiftUI's nodes (`SwiftUI.AccessibilityNode`, every SwiftUI control but a text field) implement the same methods
/// without declaring it, so a cast to the protocol missed them all. Those are read by calling the same methods, each only
/// when the object implements it. A table's and a list's rows and cells (`NSOutlineRow`,
/// `NSTableViewCellMockElement`) have none of them, only AppKit's older attributes: read by those, or everything inside
/// a `List` was missing (2026-12-22).
@MainActor
struct RemoteLayerAXElement {
    let object: NSObject
    private let typed: (any NSAccessibilityProtocol)?

    init?(_ object: NSObject) {
        typed = object as? any NSAccessibilityProtocol
        guard typed != nil || object.responds(to: #selector(NSAccessibilityProtocol.accessibilityRole))
            || object.responds(to: #selector(RemoteLayerAttributeMethods.attributeNames)) else { return nil }
        self.object = object
    }

    /// The older attribute that says what each method does.
    private static let attributes: [Selector: String] = [
        #selector(NSAccessibilityProtocol.accessibilityRole): "AXRole", #selector(NSAccessibilityProtocol.accessibilitySubrole): "AXSubrole",
        #selector(NSAccessibilityProtocol.accessibilityHelp): "AXHelp", #selector(NSAccessibilityProtocol.isAccessibilityEnabled): "AXEnabled",
        #selector(NSAccessibilityProtocol.isAccessibilityFocused): "AXFocused", #selector(NSAccessibilityProtocol.accessibilityParent): "AXParent",
        #selector(NSAccessibilityProtocol.accessibilityChildren): "AXChildren", #selector(NSAccessibilityProtocol.accessibilityLabel): "AXDescription",
        #selector(NSAccessibilityProtocol.accessibilityTitle): "AXTitle", #selector(NSAccessibilityProtocol.accessibilityValue): "AXValue",
        #selector(NSAccessibilityProtocol.accessibilityIdentifier): "AXIdentifier",
    ]

    /// An attribute the object lists, or nil: AppKit raises for one it does not have.
    private func attribute(_ name: String) -> Any? {
        let list = #selector(RemoteLayerAttributeMethods.attributeNames), get = #selector(RemoteLayerAttributeMethods.attributeValue(_:))
        guard object.responds(to: list), object.responds(to: get),
              let names = object.perform(list)?.takeUnretainedValue() as? [String], names.contains(name) else { return nil }
        return object.perform(get, with: name)?.takeUnretainedValue()
    }

    /// What the method answers (an object, a Bool or a rectangle as an `NSValue`), or the older attribute for it when the
    /// object does not implement the method; nil with neither.
    func read(_ selector: Selector) -> Any? {
        guard object.responds(to: selector) else { return Self.attributes[selector].flatMap(attribute) }
        guard let method = class_getInstanceMethod(object_getClass(object), selector), let types = method_getTypeEncoding(method) else { return nil }
        let code = method_getImplementation(method), answers = String(cString: types)
        // The encoding starts with the type the method returns.
        if answers.hasPrefix("@") { return object.perform(selector)?.takeUnretainedValue() }
        if answers.hasPrefix("B") || answers.hasPrefix("c") {
            return unsafeBitCast(code, to: (@convention(c) (NSObject, Selector) -> ObjCBool).self)(object, selector).boolValue
        }
        guard answers.hasPrefix("{CGRect") else { return nil }
        return NSValue(rect: unsafeBitCast(code, to: (@convention(c) (NSObject, Selector) -> NSRect).self)(object, selector))
    }

    var isElement: Bool {
        if let typed { return typed.isAccessibilityElement() }
        if let element = read(#selector(NSAccessibilityProtocol.isAccessibilityElement)) as? Bool { return element }
        return read(#selector(RemoteLayerAttributeMethods.isIgnored)) as? Bool == false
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
        if let frame = read(#selector(NSAccessibilityElementProtocol.accessibilityFrame)) as? NSValue { return frame.rectValue }
        guard let place = attribute("AXPosition") as? NSValue, let size = attribute("AXSize") as? NSValue else { return .zero }
        return NSRect(origin: place.pointValue, size: size.sizeValue)
    }
    var isEnabled: Bool {
        if let typed { return typed.isAccessibilityEnabled() }
        return read(#selector(NSAccessibilityProtocol.isAccessibilityEnabled)) as? Bool ?? true
    }
    var isFocused: Bool {
        if let typed { return typed.isAccessibilityFocused() }
        return read(#selector(NSAccessibilityProtocol.isAccessibilityFocused)) as? Bool ?? false
    }
    var parent: NSObject? {
        if let typed { return typed.accessibilityParent() as? NSObject }
        return read(#selector(NSAccessibilityProtocol.accessibilityParent)) as? NSObject
    }
    /// A table's are its header and the rows on show: reading a row makes its views, and a table may have thousands.
    var children: [NSObject]? {
        if object is NSTableView, let typed, let rows = typed.accessibilityVisibleRows() as? [NSObject] {
            return [typed.accessibilityHeader() as? NSObject].compactMap(\.self) + rows
        }
        if let typed { return typed.accessibilityChildren() as? [NSObject] }
        return read(#selector(NSAccessibilityProtocol.accessibilityChildren)) as? [NSObject]
    }

    /// Its label, else its title, else its placeholder. A button that shows a title beside an image is named by the
    /// title when its label only describes the image: AppKit labels `NSButton(title: "Add Circle", image: circle)` with
    /// the symbol's description ("Circle"), so the words a person sees were missing from the tree (the pane app
    /// campaign's 10-appkit-port).
    var label: String {
        let candidates: [String?] = if let typed {
            [typed.accessibilityLabel(), typed.accessibilityTitle(), typed.accessibilityPlaceholderValue()]
        } else {
            [read(#selector(NSAccessibilityProtocol.accessibilityLabel)) as? String, read(#selector(NSAccessibilityProtocol.accessibilityTitle)) as? String,
             read(#selector(NSAccessibilityProtocol.accessibilityPlaceholderValue)) as? String]
        }
        let label = candidates.compactMap { $0 }.first { !$0.isEmpty } ?? ""
        return Self.shownTitle(of: object, labelled: label) ?? label
    }

    /// The title a button shows beside its image, when `label` is only that image's description and the title has
    /// words (a "←" title says less than a "Back" label, even one that matches the symbol's own description).
    static func shownTitle(of object: NSObject, labelled label: String) -> String? {
        let shown: (title: String, image: NSImage?, position: NSControl.ImagePosition)? = if let button = object as? NSButton {
            (button.title, button.image, button.imagePosition)
        } else if let cell = object as? NSButtonCell {
            (cell.title, cell.image, cell.imagePosition)
        } else {
            nil
        }
        guard let shown, shown.title.rangeOfCharacter(from: .letters) != nil, shown.position != .imageOnly, label != shown.title,
              let image = shown.image else {
            return nil
        }
        let described = [image.accessibilityDescription, image.name()].compactMap { $0?.lowercased() }
        return label.isEmpty || described.contains(label.lowercased()) ? shown.title : nil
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

    /// The identifier the app gave it. A control's element is its cell, which has none of its own: the control's.
    var identifier: String? {
        let own = typed?.accessibilityIdentifier() ?? read(#selector(NSAccessibilityProtocol.accessibilityIdentifier)) as? String
        return [own, view?.accessibilityIdentifier()].compactMap { $0 }.first { !$0.isEmpty }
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

    /// The operation the destination took last (`draggingUpdated` defaults to it, as in AppKit).
    private var operation: NSDragOperation = []

    /// AppKit's own `draggingUpdated` (NSView's, which NSImageView and NSTextField keep) returns the last operation,
    /// which it asks the dragging info for by this selector: without it a drag over such a view took the helper down.
    @objc(_lastDragDestinationOperation) var lastDragDestinationOperation: NSDragOperation { operation }

    /// Gives the drag at its current point to `view`, the registered view there (``registeredView(in:)``), as AppKit's
    /// drag does: `draggingExited` to the view it leaves, `draggingEntered` or `draggingUpdated`, then on a drop
    /// `prepareForDragOperation`, `performDragOperation` and `concludeDragOperation`. Each is optional
    /// (NSDraggingDestination) and goes only to a view that implements it: a view registered for a type with none of
    /// them took the helper down (`doesNotRecognizeSelector`, 2026-12-15 app campaign). The operation and whether a
    /// drop was taken.
    func deliver(_ phase: RemoteLayerMessage.DragPhase, to view: NSView?) -> (NSDragOperation, Bool) {
        if destination !== view {
            if let old = destination, old.responds(to: #selector(NSDraggingDestination.draggingExited(_:))) { old.draggingExited(self) }
            destination = view
            operation = []
            if let view, view.responds(to: #selector(NSDraggingDestination.draggingEntered(_:))) { operation = view.draggingEntered(self) }
        } else if let view, view.responds(to: #selector(NSDraggingDestination.draggingUpdated(_:))) {
            operation = view.draggingUpdated(self)
        }
        guard let view else { return ([], false) }
        switch phase {
        case .exit:
            if view.responds(to: #selector(NSDraggingDestination.draggingExited(_:))) { view.draggingExited(self) }
        case .drop:
            let prepared = !view.responds(to: #selector(NSDraggingDestination.prepareForDragOperation(_:))) || view.prepareForDragOperation(self)
            guard prepared, view.responds(to: #selector(NSDraggingDestination.performDragOperation(_:))) else { return (operation, false) }
            let accepted = view.performDragOperation(self)
            if view.responds(to: #selector(NSDraggingDestination.concludeDragOperation(_:))) { view.concludeDragOperation(self) }
            return (operation, accepted)
        case .enter, .update:
            break
        }
        return (operation, false)
    }

    /// The deepest, frontmost view under the drag's point registered for one of the pasteboard's types, as AppKit's drag
    /// finds it: by frame, not `hitTest`, and by type conformance (``takes(_:as:)``). SwiftUI's drop view (`.onDrop`,
    /// `.dropDestination`) is a subview no click hits, registered for `public.data` and `public.item`, so walking up from
    /// the view a click would hit, matching types exactly, found nothing and a SwiftUI helper never got a drop.
    func registeredView(in window: NSWindow) -> NSView? {
        guard let content = window.contentView else { return nil }
        let types = Set(draggingPasteboard.types ?? [])
        return Self.registered(in: content, at: content.convert(draggingLocation, from: nil), types: types)
    }

    private static func registered(in view: NSView, at point: NSPoint, types: Set<NSPasteboard.PasteboardType>) -> NSView? {
        guard !view.isHidden, view.bounds.contains(point) else { return nil }
        for subview in view.subviews.reversed() {
            if let found = registered(in: subview, at: subview.convert(point, from: view), types: types) { return found }
        }
        return view.registeredDraggedTypes.contains { registered in types.contains { takes($0, as: registered) } } ? view : nil
    }

    /// Whether a view registered for `registered` takes a drag holding `type`: the same type, or one that conforms to
    /// it (a file URL to `public.item`, which SwiftUI's drop view registers for), as AppKit matches them.
    static func takes(_ type: NSPasteboard.PasteboardType, as registered: NSPasteboard.PasteboardType) -> Bool {
        if type == registered { return true }
        guard let have = UTType(type.rawValue), let want = UTType(registered.rawValue) else { return false }
        return have.conforms(to: want)
    }
}
