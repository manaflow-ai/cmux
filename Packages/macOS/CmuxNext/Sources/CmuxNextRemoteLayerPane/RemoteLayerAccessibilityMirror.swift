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

    /// The helper's tree changed (or the helper is gone: `[]`).
    func update(_ nodes: [RemoteLayerMessage.AccessibilityNode], in pane: RemoteLayerPaneView) {
        let nodes = nodes.count > Self.maxNodes ? Array(nodes.prefix(Self.maxNodes)) : nodes
        guard nodes != self.nodes else { return }
        self.nodes = nodes
        var elements: [Int: RemoteLayerAccessibilityElement] = [:]
        var childIDs: [Int: [Int]] = [:]
        elements.reserveCapacity(nodes.count)
        for node in nodes {
            let element = self.elements[node.id] ?? RemoteLayerAccessibilityElement()
            element.node = node
            element.pane = pane
            elements[node.id] = element
            childIDs[node.parent, default: []].append(node.id)
        }
        for node in nodes {
            let parent: Any = node.parent >= 0 ? (elements[node.parent] as Any? ?? pane) : pane
            elements[node.id]?.setAccessibilityParent(parent)
            elements[node.id]?.childElements = (childIDs[node.id] ?? []).compactMap { elements[$0] }
        }
        self.elements = elements
        self.childIDs = childIDs
        NSAccessibility.post(element: pane, notification: .layoutChanged)
    }

    /// The top-level elements (the helper's content view's children: its own node is the pane).
    func children(of pane: RemoteLayerPaneView) -> [Any] {
        let top = childIDs[-1] ?? []
        // The helper's content view is node 0: its children stand for the pane's.
        let ids = top.count == 1 ? (childIDs[top[0]] ?? []) : top
        return ids.compactMap { elements[$0] }
    }

    func element(_ id: Int) -> RemoteLayerAccessibilityElement? { elements[id] }

    /// The mirrored nodes (`remoteLayer.tree`, `debug.remote_layer {op: "ax"}`): an agent finds the helper's controls by
    /// label, as VoiceOver does. The words are the helper's, another app's: whoever reads them takes them as such.
    var treeReport: [[String: Any]] {
        nodes.map { ["id": $0.id, "parent": $0.parent, "role": $0.role, "label": $0.label, "value": $0.value,
                     "x": $0.x, "y": $0.y, "width": $0.width, "height": $0.height, "focused": $0.focused] }
    }
}

/// One of the helper's accessible elements, in cmux's tree. Nonisolated like its AppKit superclass; the mirror sets its
/// properties on the main thread, where AppKit also asks for them.
nonisolated final class RemoteLayerAccessibilityElement: NSAccessibilityElement {
    var node = RemoteLayerMessage.AccessibilityNode(id: 0, parent: -1, role: "AXUnknown", x: 0, y: 0, width: 0, height: 0)
    weak var pane: RemoteLayerPaneView?
    /// Its children, in the helper's order (the tree has no cycles: a child never holds its parent).
    var childElements: [RemoteLayerAccessibilityElement] = []

    override func accessibilityRole() -> NSAccessibility.Role? { NSAccessibility.Role(rawValue: node.role) }
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { node.subrole.isEmpty ? nil : NSAccessibility.Subrole(rawValue: node.subrole) }
    override func accessibilityLabel() -> String? { node.label.isEmpty ? nil : node.label }
    override func accessibilityValue() -> Any? { node.value.isEmpty ? nil : node.value }
    override func accessibilityHelp() -> String? { node.help.isEmpty ? nil : node.help }
    override func isAccessibilityEnabled() -> Bool { node.enabled }
    override func isAccessibilityFocused() -> Bool { node.focused }
    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityChildren() -> [Any]? { childElements }

    /// The node's frame (points from the pane's top left) on screen.
    override func accessibilityFrame() -> NSRect {
        let node = node, pane = pane
        // main-proof: AppKit serves accessibility requests to an element on the main thread
        return MainActor.assumeIsolated {
            guard let pane, let window = pane.window else { return .zero }
            let local = NSRect(x: node.x, y: pane.bounds.height - node.y - node.height, width: node.width, height: node.height)
            return window.convertToScreen(pane.convert(local, to: nil))
        }
    }

    private func perform(_ verb: RemoteLayerMessage.AccessibilityVerb) -> Bool {
        guard node.actions.contains(verb) else { return false }
        let id = node.id, pane = pane
        // main-proof: AppKit serves accessibility requests to an element on the main thread
        return MainActor.assumeIsolated { pane?.session?.send { .accessibilityAction(.init(seq: $0, id: id, verb: verb)) } ?? false }
    }

    override func accessibilityPerformPress() -> Bool { perform(.press) }
    override func accessibilityPerformIncrement() -> Bool { perform(.increment) }
    override func accessibilityPerformDecrement() -> Bool { perform(.decrement) }
    override func setAccessibilityFocused(_ focused: Bool) {
        if focused { _ = perform(.focus) }
    }
}
