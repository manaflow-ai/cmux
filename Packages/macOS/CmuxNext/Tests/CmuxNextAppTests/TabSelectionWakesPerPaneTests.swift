import CmuxNextBridge
import CmuxNextCompat
import Testing

/// Tab selection memory keeps each pane's selection and each workspace's focused pane in an `ObservedMap`, read per
/// sidebar row (`SidebarFaceBatch`: 336 ms and 463 ms stalls at 1,200 workspaces, most of it a key path made per read
/// while the map was a generic `@Observable` class). With per-key cells that are not generic, the wakes stay per key:
/// a selection in pane X wakes the readers of pane X only, the same selection again wakes nobody, and the first
/// selection of a pane wakes the reader that waited on it. Each count is the same at 200 and 1,200 panes.
@MainActor
struct TabSelectionWakesPerPaneTests {
    /// One observer of one read, armed again before each step (a woken row maps again before the next change).
    private final class Reader {
        let tracking = SingleArmedTracking()
        let read: () -> Void
        init(_ read: @escaping () -> Void) { self.read = read }
        func arm() { tracking.track(shape: [], read, onChange: {}) }
    }

    @Test(arguments: [200, 1_200])
    func aSelectionWakesTheReadersOfItsPaneOnly(_ size: Int) {
        let memory = TabSelectionMemory()
        let panes = (0..<size).map { "pane-\($0)" }
        let workspaces = (0..<size).map { "ws-\($0)" }
        for (pane, workspace) in zip(panes, workspaces) {
            memory.select("\(pane)-tab-0", in: pane)
            memory.focus(pane, in: workspace)
        }
        let readers = panes.map { pane in Reader { _ = memory.selection(in: pane) } }
            + workspaces.map { workspace in Reader { _ = memory.focusedPane(in: workspace) } }
            + [Reader { _ = memory.selection(in: "pane-new") }]
        func step(_ change: () -> Void) -> Int {
            for reader in readers { reader.arm() }
            let wakes = ObservationWakes()
            ObservationWakes.$current.withValue(wakes) { change() }
            return wakes.count
        }

        let select = step { memory.select("pane-1-tab-1", in: "pane-1") }
        #expect(select == 1, "a selection in one pane woke \(select) readers (want 1: that pane's)")
        let same = step { memory.select("pane-1-tab-1", in: "pane-1") }
        #expect(same == 0, "the same selection again woke \(same) readers")
        let first = step { memory.select("pane-new-tab-0", in: "pane-new") }
        #expect(first == 1, "the first selection of a pane woke \(first) readers (want 1: the reader waiting on it)")
        let focus = step { memory.focus("pane-2", in: "ws-1") }
        #expect(focus == 1, "a focus in one workspace woke \(focus) readers (want 1: that workspace's)")
        let sameFocus = step { memory.focus("pane-2", in: "ws-1") }
        #expect(sameFocus == 0, "a focus that stays on its pane woke \(sameFocus) readers")
        #expect(memory.selection(in: "pane-1") == "pane-1-tab-1" && memory.focusedPane(in: "ws-1") == "pane-2")
    }
}
