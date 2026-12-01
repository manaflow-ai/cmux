import AppKit
import CmuxNextCompat
@testable import CmuxNextSidebar
import Testing

/// a136 (CMUX NEXT Stable perf): a listed workspace's status, title or step patches its row in place
/// (`SidebarListView.patchRowsNow`), and the row's content reads the layout options. Those options measured every
/// pinned block again (`blockHeights`: one `sidebar_region_layout` call into Rust per block), which no row's content
/// reads: 11 % of the main thread while 15 of 400 workspaces ticked (fleet profile, cmux-austin-mini-0). A patch
/// measures no block; a block's own change still does (`patchBlocks`, a list layout).
@MainActor @Suite(.serialized, .closesItsWindows)
struct SidebarRowPatchLaysOutNoBlocksTests {
    /// What crossed the Swift-to-Rust bridge while `body` ran.
    private func bridge(_ body: () -> Void) -> BridgeByteMeter.Reading {
        let meter = BridgeByteMeter()
        BridgeByteMeter.$current.withValueInTask(meter, operation: body)
        return meter.reading
    }

    @Test func aListedRowsPatchMeasuresNoPinnedBlock() throws {
        let (model, sidebar) = SidebarPinnedTileStatusInPlaceTests.sidebar()
        try #require(SidebarPinnedTileStatusInPlaceTests.pinView(sidebar) != nil, "the fixture's list draws no pinned block")
        let id = WorkspaceID("ws-3")
        var row = try #require(model.sections.flatMap(\.workspaces).first { $0.id == id })
        let rowView = try #require(sidebar.list.rowViews[.workspace(id)])
        let frame = rowView.frame
        var reads: [BridgeByteMeter.Reading] = []
        for tick in 0..<8 {
            row.title = "Workspace 3, tick \(tick)"
            let patched = row
            reads.append(bridge { sidebar.list.patchRows([patched]) })
        }
        let layouts = reads.map { $0.ops["sidebar." + RustSidebarRegion.layoutOp]?.calls ?? 0 }
        #expect(layouts.allSatisfy { $0 == 0 }, "8 row patches laid out the pinned blocks \(layouts) times:\n\(reads.last?.summary ?? "")")
        #expect(sidebar.list.workspaces[id]?.title == "Workspace 3, tick 7", "the patch did not reach the row")
        #expect(sidebar.list.rowViews[.workspace(id)]?.frame == frame, "a same-height patch moved the row")
    }
}
