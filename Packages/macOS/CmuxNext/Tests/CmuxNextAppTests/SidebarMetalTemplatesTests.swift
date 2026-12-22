import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import Testing

/// A row laid out again draws from its own template (`SidebarMetalTemplates`), so AppKit lays out and displays only what
/// changed in it; a long scroll keeps at most `limit` templates.
///
/// Regression: one shared template per row class took every field of each row in turn, and AppKit laid out and displayed
/// all of it for every row (60% of the Metal rows' layout in the n5000 drag profile on cmux19).
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalTemplatesTests {
    typealias Run = SidebarMetalDragParityTests.Run

    init() { Motion.reduceMotionOverride = true }

    @Test func aRowLaidOutAgainDrawsFromItsOwnTemplate() throws {
        let run = Run(metal: true, height: 520, nodes: Run.fixture(loose: 2_000))
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        metal.flush()
        _ = metal.view.surface.renderImage()
        let before = metal.counters
        let w5 = SidebarRowKey.workspace(WorkspaceID("w5"))
        metal.rowsChanged([w5])
        metal.flush()
        _ = metal.view.surface.renderImage()
        #expect(metal.counters.templatesKept - before.templatesKept >= 1, "w5 did not draw from its own template")
        #expect(metal.counters.templatesMade == before.templatesMade, "laying w5 out again made a template")
        #expect(metal.counters.templatesRetaken == before.templatesRetaken, "laying w5 out again took another row's template")

        // A scroll through the list: the templates stay at their limit, the rows past it take the oldest ones.
        for target in stride(from: 100, through: 1_900, by: 100) {
            run.scroll(toY: try run.row(.workspace(WorkspaceID("w\(target)"))).y)
            metal.flush()
            _ = metal.view.surface.renderImage()
            #expect(metal.view.engine.lastFrame.blankRows == 0, "rows at w\(target) drew nothing")
        }
        #expect(metal.templates.count <= SidebarMetalTemplates.limit, "\(metal.templates.count) templates held")
        #expect(metal.counters.templatesRetaken > 0, "a scroll past the limit made a template for every row")
        print("METALTEMPLATES held=\(metal.templates.count) made=\(metal.counters.templatesMade) kept=\(metal.counters.templatesKept) retaken=\(metal.counters.templatesRetaken)")
    }
}
