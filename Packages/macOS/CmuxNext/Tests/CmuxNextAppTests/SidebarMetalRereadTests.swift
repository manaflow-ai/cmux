import AppKit
import CmuxMetalListCore
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import Testing

/// An apply lays out again only the Metal rows whose drawing reads what changed (`SidebarMetalList+Reread`): the
/// workspace that changed, and a group header whose roll-up of its members changed. Every other row keeps its drawing.
///
/// Regression: every apply laid out every row on screen again (each a template configured, displayed and compiled), so
/// 50 rows streaming cost the main thread 12 ms per frame at p95 against 7 ms for today's views (list bench, cmux23).
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalRereadTests {
    typealias Run = SidebarMetalDragParityTests.Run

    init() { Motion.reduceMotionOverride = true }

    @Test func anApplyLaysOutOnlyTheRowsWhoseDrawingChanged() throws {
        let run = Run(metal: true, height: 520)
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        metal.flush()
        _ = metal.view.surface.renderImage()
        let w5 = SidebarRowKey.workspace(WorkspaceID("w5"))
        let drawn = try #require(metal.drawnInputs[w5], "w5 was not drawn")
        let visible = metal.view.engine.lastFrame.rows.count
        // Rows with no inputs of their own (not a workspace or a group header) lay out again on every apply.
        let visibleHeaders = metal.view.engine.lastFrame.rows.filter { !$0.id.hasPrefix("w:") && !$0.id.hasPrefix("g:") }.count

        // The same model applied again: only the rows with no inputs lay out again.
        var before = metal.view.engine.counters.rowsLaidOut
        _ = run.list.showModelChange(animates: false)
        metal.flush()
        _ = metal.view.surface.renderImage()
        let unchanged = metal.view.engine.counters.rowsLaidOut - before
        #expect(unchanged <= visibleHeaders, "an apply with no change laid out \(unchanged) rows (\(visibleHeaders) headers shown)")

        // One workspace renamed: it lays out again with its new title; no other workspace row or group header.
        var sections = run.list.model.sections
        let index = try #require(sections[0].nodes.firstIndex { if case let .workspace(ws) = $0 { ws.id == WorkspaceID("w5") } else { false } })
        sections[0].nodes[index] = .workspace(SidebarWorkspace(id: WorkspaceID("w5"), title: "w5 renamed"))
        run.list.model.sections = sections
        before = metal.view.engine.counters.rowsLaidOut
        _ = run.list.showModelChange(animates: false)
        metal.flush()
        _ = metal.view.surface.renderImage()
        let renamed = metal.view.engine.counters.rowsLaidOut - before
        #expect(metal.drawnInputs[w5] != drawn, "w5 was not drawn again after its title changed")
        #expect(metal.drawnInputs[w5] == metal.inputs(of: w5, in: run.list), "w5 was drawn with inputs that are not the model's")
        #expect(renamed >= 1, "the renamed row did not lay out again")
        #expect(renamed <= visibleHeaders + 1, "a rename laid out \(renamed) of \(visible) rows (\(visibleHeaders) headers shown)")
        print("METALREREAD visible=\(visible) headers=\(visibleHeaders) unchanged=\(unchanged) renamed=\(renamed)")
    }

    /// The end of a pointer gesture (`syncRowStates`) lays out only the rows whose state changed: none but the rows with
    /// no inputs when nothing did, and the row a multi-selection added, drawn as a list with nothing kept draws it.
    /// Regression: it laid out every row on screen, a frame of every row's layout in the fling over the list (n50
    /// over-list fling on cmux19: main thread 27 ms in that frame, CPU p95 old 21.1 ms, Metal 28.3).
    @Test func aGesturesEndLaysOutOnlyTheRowsWhoseStateChanged() throws {
        let run = Run(metal: true, height: 520)
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        func frame() -> Data? {
            metal.flush()
            return metal.view.surface.renderImage().flatMap { $0.dataProvider?.data as Data? }
        }
        let first = try #require(frame(), "the Metal list rendered no frame")
        let visible = metal.view.engine.lastFrame.rows.count
        let headers = metal.view.engine.lastFrame.rows.filter { !$0.id.hasPrefix("w:") && !$0.id.hasPrefix("g:") }.count

        var before = metal.view.engine.counters.rowsLaidOut
        run.list.syncRowStates()
        let same = try #require(frame(), "no frame after the gesture's end")
        let unchanged = metal.view.engine.counters.rowsLaidOut - before
        #expect(unchanged <= headers, "a gesture's end with no change laid out \(unchanged) of \(visible) rows (\(headers) headers)")
        #expect(same == first, "a gesture's end with no change drew the list differently")

        // A multi-selection (a command-click): its secondary fill reaches the Metal list only through `syncRowStates`.
        let w5 = WorkspaceID("w5"), w7 = WorkspaceID("w7")
        run.list.selectedRowKey = .workspace(w5)
        run.list.model.selection = [w5]
        _ = try #require(frame(), "no frame with w5 selected")
        before = metal.view.engine.counters.rowsLaidOut
        run.list.model.selection = [w5, w7]
        run.list.syncRowStates()
        let added = try #require(frame(), "no frame with w7 added to the selection")
        let moved = metal.view.engine.counters.rowsLaidOut - before
        print("METALSTATES visible=\(visible) headers=\(headers) unchanged=\(unchanged) added=\(moved)")
        #expect(moved >= 1, "the row the selection added did not lay out again")
        #expect(moved <= headers + 1, "adding one row to the selection laid out \(moved) of \(visible) rows (\(headers) headers)")

        metal.looks.removeAll()
        metal.lineLooks.removeAll()
        metal.view.engine.invalidateAllRows()
        let fresh = try #require(frame(), "no frame with nothing kept")
        #expect(fresh == added, "the selection after the gesture's end does not draw as a list with nothing kept draws it")
    }

    /// A group header lays out again when what it shows of its members changes, not on every member's tick.
    /// Regression: every apply laid out every header on screen (n500 stream CPU p95 old 3.6 ms, Metal 14.0 on cmux19).
    @Test func aMemberTickLaysOutOnlyTheHeaderItChanges() throws {
        let run = Run(metal: true, height: 520)
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        metal.flush()
        _ = metal.view.surface.renderImage()
        func display(_ id: String) -> ListRowDisplay? { metal.view.engine.lastFrame.rows.first { $0.id == id }?.display }
        func edit(_ group: String, _ member: String, _ change: (inout SidebarWorkspace) -> Void) throws {
            var sections = run.list.model.sections
            let at = try #require(sections[0].nodes.firstIndex { if case let .group(g) = $0 { g.id == GroupID(group) } else { false } })
            guard case var .group(g) = sections[0].nodes[at] else { return }
            let member = try #require(g.workspaces.firstIndex { $0.id == WorkspaceID(member) })
            change(&g.workspaces[member])
            sections[0].nodes[at] = .group(g)
            run.list.model.sections = sections
            _ = run.list.showModelChange(animates: false)
            metal.flush()
            _ = metal.view.surface.renderImage()
        }
        let open = try #require(display("g:g"), "the g header is not drawn")
        let closed = try #require(display("g:c"), "the c header is not drawn")
        let empty = try #require(display("g:e"), "the e header is not drawn")
        #expect(metal.drawnInputs[.group(GroupID("c"))] != nil, "the c header was drawn with no inputs kept")

        try edit("g", "m1") { $0.title = "m1 renamed" }
        #expect(display("g:g") === open, "a member's new title laid out its group's header, which shows no titles")
        #expect(display("g:c") === closed && display("g:e") === empty, "a member's new title laid out another group's header")

        try edit("c", "c1") { $0.activity = .error }
        #expect(display("g:c") !== closed, "a folded group's member failed and its header kept the mark it had")
        #expect(display("g:g") === open && display("g:e") === empty, "a member's failure laid out another group's header")
    }

    /// A held drag over a collapsed group's header: the header lays out again with its drop fill (its mark,
    /// `rowMarks`), and a row the drag only moves or lifts past keeps its drawing. Regression: the drop target was in
    /// the list-wide inputs, which only an apply reads, so with rows that keep their drawing when they move the header
    /// never drew its fill mid-drag; and the lift laid out every row on screen again (`suppressed`).
    @Test func aDropTargetLaysOutTheRowItMarks() throws {
        let run = Run(metal: true, height: 520)
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        metal.flush()
        _ = metal.view.surface.renderImage()
        func display(_ id: String) -> ListRowDisplay? { metal.view.engine.lastFrame.rows.first { $0.id == id }?.display }
        let headerBefore = try #require(display("g:c"), "the c header is not drawn")
        let otherBefore = try #require(display("w:w6"), "w6 is not drawn")

        let header = try run.row(.group(GroupID("c")))
        try run.drag(.workspace(WorkspaceID("w1"))) { card in header.y + header.height / 2 - card.midY }
        _ = metal.view.surface.renderImage()
        #expect(run.list.highlightsDropGroup(GroupID("c")), "the card over c's header does not drop into c: \(String(describing: run.list.drag?.target))")
        #expect(metal.rowMarks(run.list)[.group(GroupID("c"))] == 2, "c's drop fill is not among the Metal list's marks")
        #expect(display("g:c") !== headerBefore, "the drop target's header kept the drawing it had with no fill")
        #expect(display("w:w6") === otherBefore, "a row the drop target does not mark laid out again")
        run.drop()
    }

    /// Whether the Metal list draws a header depends on whether it is stuck (`hides`): any change of the stuck header,
    /// on any path, lays out the header that let go and the one that sticks. Regression: a fold of the stuck group
    /// (`keepStuckHeaderForFold`) let the stuck header go without a word to the Metal list.
    @Test func aStuckHeaderThatLetsGoLaysOutAgain() throws {
        let run = Run(metal: true, height: 520)
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        metal.flush()
        _ = metal.view.surface.renderImage()
        let g = GroupID("g")
        run.list.stuckHeader = SidebarStuckHeader(key: .group(g), group: g, frame: .zero, restY: 0)
        #expect(metal.needsFlush, "a header that sticks scheduled no Metal flush")
        metal.flush()
        _ = metal.view.surface.renderImage()
        #expect(metal.leavesSlot(.group(g), in: run.list), "the Metal list draws the stuck header under its view")
        run.list.stuckHeader = nil
        #expect(metal.needsFlush, "a stuck header that let go scheduled no Metal flush")
        let before = metal.view.engine.counters.rowsLaidOut
        metal.flush()
        _ = metal.view.surface.renderImage()
        #expect(!metal.leavesSlot(.group(g), in: run.list), "the Metal list still leaves the header that let go to its view")
        #expect(metal.view.engine.counters.rowsLaidOut > before, "the header that let go kept the empty drawing it had while stuck")
    }

    @Test func aListWideChangeLaysOutEveryRow() throws {
        let run = Run(metal: true, height: 520)
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        metal.flush()
        _ = metal.view.surface.renderImage()
        let visible = metal.view.engine.lastFrame.rows.count
        let before = metal.view.engine.counters.rowsLaidOut
        // The keyboard focus ring: every row reads whether it shows. An apply reads it again (`applied`).
        run.list.showsFocusRing.toggle()
        metal.applied(animated: false)
        metal.flush()
        _ = metal.view.surface.renderImage()
        let relaid = metal.view.engine.counters.rowsLaidOut - before
        #expect(relaid >= visible - 1, "a list-wide change laid out \(relaid) of \(visible) rows")
    }
}
