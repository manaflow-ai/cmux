import CmuxNextFocus
import Foundation
import Testing

/// The panes a zoom hides (close-focus.md, "Zoom") go to the reducer only when the linked reducer says it reads them
/// (`cmux_focus_topology_features` bit 0): an older reducer would take their column as a real one. Driven through the
/// focus machine's own C topology call, with the capability's two answers.
@Suite struct FocusHiddenPanesWireTests {
    /// One screen, zoomed on c: c is shown; a, b and d are hidden. The history: c, d, b, a (d used before c).
    private static func zoomed(hidden: [[String]]) -> FocusTopology {
        FocusTopology(workspace: "w", panes: [.init(id: "c", tabs: [.init(id: "tc", kind: .terminal)], selected: "tc")],
                      screens: [[.init(id: "s1", panes: ["c"])]], hidden: hidden)
    }

    private static func unzoomed(without closed: String?) -> FocusTopology {
        let ids: [String] = ["a", "b", "c", "d"].filter { $0 != closed }  // typed: against the optional `closed`, [String?]
        return FocusTopology(workspace: "w", panes: ids.map { .init(id: $0, tabs: [.init(id: "t" + $0, kind: .terminal)], selected: "t" + $0) },
                             screens: [[.init(id: "s1", panes: ids)]])
    }

    /// Visits a, b, d, c, zooms c, then the daemon's echo of Cmd-W on c: the unzoomed screen without c.
    private static func closeOfTheZoomedPane(sendsHiddenPanes: Bool) throws -> String? {
        let machine = FocusMachine(sendsHiddenPanes: sendsHiddenPanes)
        var state = FocusState()
        let opened = machine.send(.topology(Self.unzoomed(without: nil)), into: &state)
        try #require(opened != nil, "the first topology was refused")
        for pane in ["a", "b", "d", "c"] { _ = machine.send(.focusPane(pane, source: .keyboard), into: &state) }
        let zoomed = machine.send(.topology(Self.zoomed(hidden: [["a", "b", "d"]])), into: &state)
        try #require(zoomed != nil, "the zoomed topology was refused")
        let focused = state.pane
        #expect(focused == "c")
        let closed = machine.send(.topology(Self.unzoomed(without: "c")), into: &state)
        try #require(closed != nil, "the topology without c was refused")
        return state.pane
    }

    @Test func aReducerThatReadsHiddenPanesGetsThemAndTheCloseGoesToThePaneUsedLast() throws {
        let pick = try Self.closeOfTheZoomedPane(sendsHiddenPanes: true)
        #expect(pick == "d")
    }

    /// Without the capability nothing extra is sent: the reducer sees what it saw before hidden panes existed, so
    /// the hidden panes leave its history and the close falls back to the first pane (today's behavior, a).
    @Test func withoutTheCapabilityTheReducerSeesTheTopologyOfBefore() throws {
        let pick = try Self.closeOfTheZoomedPane(sendsHiddenPanes: false)
        #expect(pick == "a")
    }

    /// A journal entry or checkpoint written before `hidden` existed decodes, with no hidden pane.
    @Test func aTopologyFromBeforeHiddenPanesDecodes() throws {
        let old = #"{"workspace":"w","panes":[{"id":"a","tabs":[{"id":"ta","kind":"terminal"}],"selected":"ta"}],"screens":[[{"id":"s1","panes":["a"],"siblings":{}}]]}"#
        let topology = try JSONDecoder().decode(FocusTopology.self, from: Data(old.utf8))
        #expect(topology.hidden.isEmpty && topology.panes.map(\.id) == ["a"])
        let encoded = try JSONEncoder().encode(Self.zoomed(hidden: [["a", "b", "d"]]))
        let decoded = try JSONDecoder().decode(FocusTopology.self, from: encoded)
        #expect(decoded.hidden == [["a", "b", "d"]], "the journal's topology loses the hidden panes")
    }
}
