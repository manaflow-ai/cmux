import AppKit
import CmuxMetalList
import CmuxMetalListCore
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import Testing

/// The Metal list over the sidebar a window mounts (`SidebarListBenchHost`: `SidebarContainerView` over its own
/// model, rows with titles, status and badges): it draws the rows' text and pictures, not only the group lines. The
/// row trees on both lists print as `METALTREE` lines.
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalRealRowTests {
    @Test func theMetalListDrawsTheRowsOfAMountedSidebar() throws {
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        defer { subject.hostView.window?.close() }
        _ = subject.pose("groups")
        let list = subject.list
        list.layoutSubtreeIfNeeded()
        let row = try #require(list.displayed.rows.first { if case .workspace = $0.key { true } else { false } })
        print("METALTREE real rowViews=\(list.rowViews.count) rows=\(list.displayed.rows.count) key=\(row.key)")
        SidebarMetalRenderParityTests.dump(list.rowViews[row.key]?.layer, "real-old", 0)
        if let view = list.rowViews[row.key] { Self.views(view, root: view, "real-old", 0) }

        SidebarMetalList.force(list, true)
        let metal = try #require(list.metal, "the Metal list did not attach")
        metal.flush()
        let template = metal.template(for: row.key, in: list)
        let frame = list.frame(for: row)
        template.frame = CGRect(origin: .zero, size: frame.size)
        template.targetSize = frame.size
        list.configure(template, row: row, animated: false)
        SidebarMetalList.settle(template)
        print("METALTREE real template=\(type(of: template)) frame=\(template.frame) window=\(template.window != nil) visibleRect=\(template.visibleRect)")
        SidebarMetalRenderParityTests.dump(template.layer, "real-metal", 0)
        Self.views(template, root: template, "real-metal", 0)
        var compiler = SidebarMetalLayerCompiler(origin: .zero, scale: 2, images: metal.images)
        var builder = ListDisplayBuilder(context: ListLayoutContext(width: frame.width, scale: 2, appearance: ListAppearance(),
                                                                    fonts: ListFontRegistry()))
        compiler.compile(template, into: &builder)
        print("METALTREE real compile rects=\(compiler.rects) texts=\(compiler.texts) pictures=\(compiler.pictures) spinners=\(compiler.spinners) dropped=\(compiler.dropped)")
        _ = metal.view.surface.renderImage()
        print("METALTREE real counters rows=\(metal.counters.rowsDrawn) rects=\(metal.counters.rects) texts=\(metal.counters.texts) pictures=\(metal.counters.pictures)")
        #expect(metal.counters.texts > 0, "the Metal list drew no row text")
        #expect(compiler.texts > 0, "a mounted row's template compiles to no text")
    }

    /// `view`'s subviews: shown or not, and whether each one's layer is in `root`'s layer tree (`METALVIEWS`).
    static func views(_ view: NSView, root: NSView, _ side: String, _ depth: Int) {
        guard depth < 5 else { return }
        for sub in view.subviews {
            var inTree = false
            var node = sub.layer
            while let current = node { if current === root.layer { inTree = true; break }; node = current.superlayer }
            let text = (sub as? NSTextField)?.stringValue ?? ""
            print("METALVIEWS \(side) \(String(repeating: "  ", count: depth))\(type(of: sub)) hidden=\(sub.isHidden) alpha=\(sub.alphaValue) frame=\(sub.frame) wantsLayer=\(sub.wantsLayer) layer=\(sub.layer != nil) inTree=\(inTree) super=\(sub.layer?.superlayer.map { "\(type(of: $0))" } ?? "-") '\(text.prefix(20))'")
            views(sub, root: root, side, depth + 1)
        }
    }
}
