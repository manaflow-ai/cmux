import AppKit
import CmuxRemoteLayerWire

/// The helper's accessibility tree as the pane's accessibility children: VoiceOver and other assistive apps read the
/// helper's controls in cmux's window, and their actions go back to the helper (``RemoteLayerMessage/AccessibilityAction``).
@MainActor
final class RemoteLayerAccessibilityMirror {
    /// The most nodes mirrored; the rest of a larger tree is cut. The SDK sends at most 2,000 (PROTOCOL.md, "Limits"),
    /// but a helper built without it may send any number, and each update runs on cmux's main thread: past this,
    /// VoiceOver reads the first 5,000 and an update stays a few milliseconds, never a stall that grows with the tree.
    static let maxNodes = 5_000

    private var nodes: [RemoteLayerMessage.AccessibilityNode] = []
    private var elements: [Int: RemoteLayerAccessibilityElement] = [:]
    /// Each parent id's children, in the helper's order (`-1`: the top level). Built once per update, so an update and
    /// a read of the children take time in proportion to the tree, not to its square.
    private var childIDs: [Int: [Int]] = [:]
    var count: Int { nodes.count }

    /// The helper's tree changed (or the helper is gone: `[]`). An assistive app may hold an element across changes, so
    /// each element stands for one control for good: it goes on with its id's node, and ends when its id leaves the
    /// tree. A helper without `stableIDs` numbers its nodes by place, so there only the elements before the first place
    /// that changed go on; after it an id may name another control.
    func update(_ nodes: [RemoteLayerMessage.AccessibilityNode], stableIDs: Bool = true, in pane: RemoteLayerPaneView) {
        let nodes = nodes.prefix(Self.maxNodes).map { Self.shown($0, stableIDs: stableIDs) }
        guard nodes != self.nodes else { return }
        let kept = stableIDs ? nodes.count : zip(nodes, self.nodes).prefix { Self.samePlace($0, $1) }.count
        self.nodes = nodes
        var elements: [Int: RemoteLayerAccessibilityElement] = [:]
        var childIDs: [Int: [Int]] = [:]
        elements.reserveCapacity(nodes.count)
        // An id twice in a tree is a helper's mistake: its first node counts, so the tree has no cycles.
        for (index, node) in nodes.enumerated() where elements[node.id] == nil {
            let element = (index < kept ? self.elements[node.id] : nil) ?? RemoteLayerAccessibilityElement()
            element.node = node
            element.pane = pane
            elements[node.id] = element
            childIDs[node.parent, default: []].append(node.id)
        }
        for (id, element) in self.elements where elements[id] !== element { element.end() }
        for node in elements.values.map(\.node) {
            let parent: Any = node.parent >= 0 ? (elements[node.parent] as Any? ?? pane) : pane
            elements[node.id]?.setAccessibilityParent(parent)
            elements[node.id]?.childElements = (childIDs[node.id] ?? []).compactMap { elements[$0] }
        }
        self.elements = elements
        self.childIDs = childIDs
        NSAccessibility.post(element: pane, notification: .layoutChanged)
        let focused = nodes.last { $0.focused }?.id
        if focused != focusedID {
            focusedID = focused
            if pane.window?.firstResponder === pane { NSAccessibility.post(element: pane.accessibilityFocusedUIElement ?? pane, notification: .focusedUIElementChanged) }
        }
    }

    /// The node with the helper's own focus (the deepest, when its containers say so too).
    private var focusedID: Int?
    var focusedElement: RemoteLayerAccessibilityElement? { focusedID.flatMap { elements[$0] } }

    /// `node` as cmux shows it: a password field's contents to nobody, whatever a helper sends; and from an older SDK,
    /// which listed press, increment and decrement for every element, only those its role can have (a press an outside
    /// client sends a text field did nothing, where its click would have focused it).
    private static func shown(_ node: RemoteLayerMessage.AccessibilityNode, stableIDs: Bool) -> RemoteLayerMessage.AccessibilityNode {
        var node = node
        if node.isSecure { node.value = "" }
        if !stableIDs {
            let steps = ["AXSlider", "AXIncrementor"].contains(node.role)
            let presses = !steps && !["AXStaticText", "AXTextField", "AXTextArea", "AXScrollArea", "AXScrollBar"].contains(node.role)
            node.keepOnly { $0 == .focus || ($0 == .press ? presses : steps) }
        }
        return node
    }

    private static func samePlace(_ a: RemoteLayerMessage.AccessibilityNode, _ b: RemoteLayerMessage.AccessibilityNode) -> Bool {
        a.id == b.id && a.parent == b.parent && a.role == b.role && a.subrole == b.subrole && a.label == b.label && a.identifier == b.identifier
    }

    /// The element shown at `point` (points from the pane's top left): the front one (a later sibling is over an
    /// earlier) with nothing inside it there, else the innermost container. A scroll area hides what it scrolled away.
    func element(at point: NSPoint) -> RemoteLayerAccessibilityElement? {
        func find(_ ids: [Int]) -> (element: RemoteLayerAccessibilityElement, leaf: Bool)? {
            var container: RemoteLayerAccessibilityElement?
            for element in ids.reversed().compactMap({ elements[$0] }) {
                let node = element.node, inside = childIDs[node.id] ?? []
                let holds = NSRect(x: node.x, y: node.y, width: node.width, height: node.height).contains(point)
                if node.role == "AXScrollArea", !holds { continue }
                let found = find(inside) ?? (holds ? (element, inside.isEmpty) : nil)
                if let found, found.leaf { return found }
                container = container ?? found?.element
            }
            return container.map { ($0, false) }
        }
        return find(topIDs)?.element
    }

    /// The pane's children: the helper's content view's children when it is the one top node (it stands for the pane).
    private var topIDs: [Int] {
        let top = childIDs[-1] ?? []
        return top.count == 1 ? (childIDs[top[0]] ?? []) : top
    }

    /// The top-level elements (the helper's content view's children: its own node is the pane).
    func children(of pane: RemoteLayerPaneView) -> [Any] {
        topIDs.compactMap { elements[$0] }
    }

    func element(_ id: Int) -> RemoteLayerAccessibilityElement? { elements[id] }

    /// The mirrored nodes (`remoteLayer.tree`, `debug.remote_layer {op: "ax"}`): an agent finds the helper's controls by
    /// label, as VoiceOver does. The words are the helper's, another app's: whoever reads them takes them as such.
    var treeReport: [[String: Any]] {
        nodes.map { ["id": $0.id, "parent": $0.parent, "role": $0.role, "identifier": $0.identifier ?? "", "label": $0.label, "value": $0.value,
                     "x": $0.x, "y": $0.y, "width": $0.width, "height": $0.height, "focused": $0.focused] }
    }
}
