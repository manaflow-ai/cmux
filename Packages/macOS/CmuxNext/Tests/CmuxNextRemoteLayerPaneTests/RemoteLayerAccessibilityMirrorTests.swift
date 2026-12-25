import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxRemoteLayerWire
import Testing

/// The helper's accessibility tree in cmux's window: each node's parent and children in the helper's order, and a
/// tree of any size never stalls cmux's main thread (an update once scanned every node for each node's children).
@MainActor @Suite(.serialized)
struct RemoteLayerAccessibilityMirrorTests {
    @Test func aTreeMirrorsItsParentsAndChildrenInTheHelpersOrder() {
        let pane = RemoteLayerPaneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let mirror = RemoteLayerAccessibilityMirror()
        // The content view (0) holds 3, 1 and 2, in that order; 1 holds 5 and 4; 6 names a parent the tree lacks.
        let nodes = [node(0, -1), node(3, 0), node(1, 0), node(5, 1), node(2, 0), node(4, 1), node(6, 99)]
        mirror.update(nodes, in: pane)
        #expect(mirror.count == 7)
        #expect(ids(mirror.children(of: pane)) == [3, 1, 2])
        #expect(mirror.element(1)?.childElements.map(\.node.id) == [5, 4])
        #expect(mirror.element(0)?.childElements.map(\.node.id) == [3, 1, 2])
        #expect(mirror.element(2)?.childElements.isEmpty == true)
        #expect(mirror.element(5)?.accessibilityParent() as? RemoteLayerAccessibilityElement === mirror.element(1))
        #expect(mirror.element(3)?.accessibilityParent() as? RemoteLayerAccessibilityElement === mirror.element(0))
        #expect(mirror.element(0)?.accessibilityParent() as? RemoteLayerPaneView === pane)
        #expect(mirror.element(6)?.accessibilityParent() as? RemoteLayerPaneView === pane)

        // A change keeps each element (VoiceOver's place in the tree) and follows the helper's new order.
        let one = mirror.element(1)
        var changed = nodes
        changed[2].label = "Renamed"
        changed.swapAt(3, 5)  // 1's children are now 4, 5
        mirror.update(changed, in: pane)
        #expect(mirror.element(1) === one)
        #expect(mirror.element(1)?.accessibilityLabel() == "Renamed")
        #expect(mirror.element(1)?.childElements.map(\.node.id) == [4, 5])

        // Two top-level nodes are the pane's children themselves.
        mirror.update([node(0, -1), node(7, -1), node(8, 0)], in: pane)
        #expect(ids(mirror.children(of: pane)) == [0, 7])
        #expect(mirror.element(0)?.childElements.map(\.node.id) == [8])

        mirror.update([], in: pane)
        #expect(mirror.count == 0)
        #expect(mirror.children(of: pane).isEmpty)
    }

    /// A helper built without the SDK may send any number of nodes: the mirror takes the first ``maxNodes``, and an
    /// update of a flat tree (every node a child of one, the worst case for a scan per node) stays quick.
    @Test func aHugeTreeIsCutAndUpdatesQuickly() {
        let pane = RemoteLayerPaneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let mirror = RemoteLayerAccessibilityMirror()
        var nodes = [node(0, -1)]
        nodes += (1..<20_000).map { node($0, 0) }
        let clock = ContinuousClock()
        let first = clock.measure { mirror.update(nodes, in: pane) }
        #expect(mirror.count == RemoteLayerAccessibilityMirror.maxNodes)
        #expect(mirror.children(of: pane).count == RemoteLayerAccessibilityMirror.maxNodes - 1)
        #expect(mirror.element(RemoteLayerAccessibilityMirror.maxNodes - 1) != nil)
        #expect(mirror.element(RemoteLayerAccessibilityMirror.maxNodes) == nil)
        nodes[1].label = "changed"
        let again = clock.measure { mirror.update(nodes, in: pane) }
        #expect(mirror.element(1)?.accessibilityLabel() == "changed")
        let gone = clock.measure { mirror.update([], in: pane) }
        #expect(gone < .milliseconds(500), "ending every element took \(gone)")
        // Generous: a few milliseconds on a fleet Mac; seconds when every node's children were found by a scan.
        #expect(first < .milliseconds(500), "the first update took \(first)")
        #expect(again < .milliseconds(500), "the second update took \(again)")
    }

    private func node(_ id: Int, _ parent: Int) -> RemoteLayerMessage.AccessibilityNode {
        .init(id: id, parent: parent, role: "AXButton", label: "node \(id)", x: 0, y: 0, width: 10, height: 10, actions: [.press])
    }

    private func ids(_ elements: [Any]) -> [Int] {
        elements.compactMap { ($0 as? RemoteLayerAccessibilityElement)?.node.id }
    }
}
