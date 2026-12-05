@testable import CmuxNextFocus
import Foundation
import Testing

/// A journal checkpoint (`cmux_input_focus_export_json`) gives its topology back on restore (`cmux_input_focus_import_json`
/// and the app's own decode), the path input replay takes. The reducer writes no `siblings` key for a column with none (a
/// column's only pane): that column must still decode, else the restore installs an empty topology.
struct FocusCheckpointTopologyTests {
    private static let topology = FocusTopology(workspace: "w", panes: [
        .init(id: "a", tabs: [.init(id: "a-tab", kind: .terminal)], selected: "a-tab"),
        .init(id: "b", tabs: [.init(id: "b-tab", kind: .terminal)], selected: "b-tab"),
        .init(id: "c", tabs: [.init(id: "c-tab", kind: .terminal)], selected: "c-tab"),
    ], screens: [[
        .init(id: "left", panes: ["a"]),
        .init(id: "right", panes: ["b", "c"], siblings: ["b": "c", "c": "b"]),
    ]])

    @Test func aCheckpointWithAOnePaneColumnRestoresItsTopology() throws {
        let machine = FocusMachine()
        var state = FocusState()
        _ = machine.send(.topology(Self.topology), into: &state)
        _ = machine.send(.focusPane("b", source: .keyboard), into: &state)
        let checkpoint = machine.checkpoint()
        #expect(checkpoint.json.contains("\"left\""), "the checkpoint has no topology: \(checkpoint.json)")
        let restored = try #require(FocusMachine().restore(checkpoint), "the checkpoint did not import")
        #expect(restored.topology == Self.topology, "restored topology: \(restored.topology)")
        #expect(restored.pane == "b")
    }
}
