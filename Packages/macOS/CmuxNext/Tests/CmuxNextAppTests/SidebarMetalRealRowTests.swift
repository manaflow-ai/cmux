import AppKit
import CmuxMetalList
import CmuxMetalListCore
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import Testing

/// The Metal list over the sidebar a window mounts (`SidebarListBenchHost`: `SidebarContainerView` over its own
/// model, rows with titles, status and badges): it draws the rows' text and pictures, not only the group lines.
///
/// Regression: AppKit adds a subview's layer to its superview's lazily, so a mounted row's title and status had layers
/// that were not among the row layer's sublayers, and a compile that walked `sublayers` alone drew every row empty
/// (`SidebarMetalLayerCompiler.children(of:)` follows the views too).
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalRealRowTests {
    @Test func theMetalListDrawsTheRowsOfAMountedSidebar() throws {
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        defer { subject.hostView.window?.close() }
        _ = subject.pose("groups")
        let list = subject.list
        try SidebarMetalStuckFoldTests.settleHost(subject)
        let row = try #require(list.displayed.rows.first { if case .workspace = $0.key { true } else { false } })

        SidebarMetalList.force(list, true)
        let metal = try #require(list.metal, "the Metal list did not attach")
        // The Metal view takes its viewport in its own layout pass, which the app's run loop runs after the attach.
        try SidebarMetalStuckFoldTests.settleHost(subject)
        metal.flush()
        let template = metal.template(for: row.key, in: list)
        let frame = list.frame(for: row)
        template.frame = CGRect(origin: .zero, size: frame.size)
        template.targetSize = frame.size
        list.configure(template, row: row, animated: false)
        SidebarMetalList.settle(template)
        var compiler = SidebarMetalLayerCompiler(origin: .zero, scale: 2, images: metal.images)
        var builder = ListDisplayBuilder(context: ListLayoutContext(width: frame.width, scale: 2, appearance: ListAppearance(),
                                                                    fonts: ListFontRegistry()))
        compiler.compile(template, into: &builder)
        _ = metal.view.surface.renderImage()
        print("METALREALROW compile rects=\(compiler.rects) texts=\(compiler.texts) pictures=\(compiler.pictures) spinners=\(compiler.spinners) dropped=\(compiler.dropped) viewport=\(metal.view.engine.lastFrame.viewportSize) clip=\(list.enclosingScrollView?.contentView.frame ?? .zero) visited=\(metal.view.engine.lastFrame.visitedRows) placed=\(metal.view.engine.lastFrame.rows.count) list rows=\(metal.counters.rowsDrawn) texts=\(metal.counters.texts) pictures=\(metal.counters.pictures)")
        #expect(compiler.texts > 0, "a mounted row's template compiles to no text")
        #expect(metal.counters.texts > 0, "the Metal list drew no row text")
    }
}
