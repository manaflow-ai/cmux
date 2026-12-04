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
        let ids = ["a", "b", "c", "d"].filter { $0 != closed }
        return FocusTopology(workspace: "w", panes: ids.map { .init(id: $0, tabs: [.init(id: "t" + $0, kind: .terminal)], selected: "t" + $0) },
                             screens: [[.init(id: "s1", panes: ids)]])
    }

    /// Visits a, b, d, c, zooms c, then the daemon's echo of Cmd-W on c: the unzoomed screen without c.
    private static func closeOfTheZoomedPane(sendsHiddenPanes: Bool) throws -> String? {
        let machine = FocusMachine(sendsHiddenPanes: sendsHiddenPanes)
        var state = FocusState()
        _ = try #require(machine.send(.topology(Self.unzoomed(without: nil)), into: &state))
        for pane in ["a", "b", "d", "c"] { _ = machine.send(.focusPane(pane, source: .keyboard), into: &state) }
        _ = try #require(machine.send(.topology(Self.zoomed(hidden: [["a", "b", "d"]])), into: &state), "the zoomed topology was refused")
        #expect(state.pane == "c")
        _ = try #require(machine.send(.topology(Self.unzoomed(without: "c")), into: &state))
        return state.pane
    }

    @Test func aReducerThatReadsHiddenPanesGetsThemAndTheCloseGoesToThePaneUsedLast() throws {
        #expect(try Self.closeOfTheZoomedPane(sendsHiddenPanes: true) == "d")
    }

    /// Without the capability nothing extra is sent: the reducer sees what it saw before hidden panes existed, so
    /// the hidden panes leave its history and the close falls back to the first pane (today's behavior, a).
    @Test func withoutTheCapabilityTheReducerSeesTheTopologyOfBefore() throws {
        #expect(try Self.closeOfTheZoomedPane(sendsHiddenPanes: false) == "a")
    }

    /// A journal entry or checkpoint written before `hidden` existed decodes, with no hidden pane.
    @Test func aTopologyFromBeforeHiddenPanesDecodes() throws {
        let old = #"{"workspace":"w","panes":[{"id":"a","tabs":[{"id":"ta","kind":"terminal"}],"selected":"ta"}],"screens":[[{"id":"s1","panes":["a"],"siblings":{}}]]}"#
        let topology = try JSONDecoder().decode(FocusTopology.self, from: Data(old.utf8))
        #expect(topology.hidden.isEmpty && topology.panes.map(\.id) == ["a"])
        let encoded = try JSONEncoder().encode(Self.zoomed(hidden: [["a", "b", "d"]]))
        #expect(try JSONDecoder().decode(FocusTopology.self, from: encoded).hidden == [["a", "b", "d"]], "the journal's topology loses the hidden panes")
    }
}
