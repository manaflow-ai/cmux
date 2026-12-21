import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import Testing

/// An apply lays out again only the Metal rows whose drawing reads what changed (`SidebarMetalList+Reread`): the
/// workspace that changed, and the headers, which roll up their members. Every other row keeps its drawing.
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
        let visibleHeaders = metal.view.engine.lastFrame.rows.filter { !$0.id.hasPrefix("w:") }.count

        // The same model applied again: only the headers lay out again.
        var before = metal.view.engine.counters.rowsLaidOut
        _ = run.list.showModelChange(animates: false)
        metal.flush()
        _ = metal.view.surface.renderImage()
        let unchanged = metal.view.engine.counters.rowsLaidOut - before
        #expect(unchanged <= visibleHeaders, "an apply with no change laid out \(unchanged) rows (\(visibleHeaders) headers shown)")

        // One workspace renamed: it lays out again with its new title, and the headers; no other workspace row.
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
