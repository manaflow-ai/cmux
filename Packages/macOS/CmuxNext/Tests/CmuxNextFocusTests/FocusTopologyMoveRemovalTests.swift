import CmuxNextFocus
import Foundation
import Testing

/// A move that empties its pane removes that pane with its tab carried to the destination: the tab
/// stays in the topology, so the reducer keeps its browser focus mode (router review F1 on #37735).
@Suite struct FocusTopologyMoveRemovalTests {
    private static let topology = FocusTopology(
        workspace: "w",
        panes: [.init(id: "left", tabs: [.init(id: "a", kind: .terminal)]), .init(id: "right", tabs: [.init(id: "b", kind: .browser)])],
        screens: [[.init(id: "c1", panes: ["left"]), .init(id: "c2", panes: ["right"])]]
    )

    @Test func theMovedTabLandsInItsDestination() {
        let after = Self.topology.removing(pane: "right", carrying: { tab in tab.id == "b" ? (pane: "left", tab: tab) : nil })
        #expect(!after.contains(pane: "right"))
        #expect(after.pane("left")?.tabs.map(\.id) == ["a", "b"])
        #expect(after.pane("left")?.tab("b")?.kind == .browser)
    }

    @Test func anUnknownDestinationDropsThePaneAsBefore() {
        #expect(Self.topology.removing(pane: "right", carrying: { tab in tab.id == "b" ? (pane: "gone", tab: tab) : nil }) == Self.topology.removing(pane: "right"))
    }

    @Test func columnSiblingsDecodeWhenOmittedAndRewriteOnRemoval() throws {
        // Rust's `skip_serializing_if = "BTreeMap::is_empty"` omits `siblings` when empty.
        let decoded = try JSONDecoder().decode(FocusTopology.Column.self, from: Data(#"{"id":"c1","panes":["p1"]}"#.utf8))
        #expect(decoded == FocusTopology.Column(id: "c1", panes: ["p1"]))
        let emptyJSON = try String(decoding: JSONEncoder().encode(decoded), as: UTF8.self)
        #expect(!emptyJSON.contains("siblings"))

        // H(p1, V(p2, p3)): removing p2 rewrites p1's sibling from p2 to p3 and drops p2.
        let split = FocusTopology(
            workspace: "w",
            panes: ["p1", "p2", "p3"].map { .init(id: $0, tabs: [.init(id: "\($0)-t", kind: .terminal)], selected: "\($0)-t") },
            screens: [[.init(id: "s1", panes: ["p1", "p2", "p3"], siblings: ["p1": "p2", "p2": "p3", "p3": "p2"])]]
        )
        let after = split.removing(pane: "p2")
        #expect(after.screens.first?.first?.siblings == ["p1": "p3"])
    }

    @Test func focusMachineEncodesColumnSiblingsOverFFI() throws {
        // H(p1, V(p2, p3)), only p2 in history (as after a relaunch): closing p2 picks its direct sibling p3, not p1.
        let machine = FocusMachine()
        var state = FocusState()
        let before = FocusTopology(
            workspace: "w",
            panes: ["p1", "p2", "p3"].map { .init(id: $0, tabs: [.init(id: "\($0)-t", kind: .terminal)], selected: "\($0)-t") },
            screens: [[.init(id: "s1", panes: ["p1", "p2", "p3"], siblings: ["p1": "p2", "p2": "p3", "p3": "p2"])]]
        )
        let checkpoint = FocusCheckpoint(json: #"{"windowKey":true,"appActive":true,"topology":{"workspace":"w","panes":[{"id":"p1","tabs":[{"id":"p1-t","kind":"terminal"}],"selected":"p1-t"},{"id":"p2","tabs":[{"id":"p2-t","kind":"terminal"}],"selected":"p2-t"},{"id":"p3","tabs":[{"id":"p3-t","kind":"terminal"}],"selected":"p3-t"}],"screens":[[{"id":"s1","panes":["p1","p2","p3"]}]]},"pane":"p2","target":{"content":{}},"overlays":[],"remembered":{"w":"p2"},"history":{"w":["p2"]},"browserFocusMode":[],"generation":0,"sidebarHidden":false,"closeFocus":"mostRecent"}"#)
        state = try #require(machine.restore(checkpoint))
        // Send the topology with `siblings` populated via the C ABI (`column_siblings`).
        _ = try #require(machine.send(.topology(before), into: &state))
        _ = try #require(machine.send(.topology(before.removing(pane: "p2")), into: &state))
        #expect(state.pane == "p3")
    }
}
