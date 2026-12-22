import AppKit
import CmuxMetalListCore
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import Testing

/// The bench's collapsed dark still drew the folded group's header, which then held the selection, with its glass bar
/// twice as strong as today's view (cmux23 r16: Metal (63,124,181), old (52,92,129) on (30,30,30), two coats of the
/// 0.474 tint). The header's own view stayed hidden and the frame placed it once (`SidebarMetalStuckFoldTests`), so
/// this test looks at everything that draws there: the frame now (its rows, fading primitives and highlights), the
/// frame rendered offscreen, and every layer of the window that paints over the header's middle.
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalSelectedFoldTests {
    @Test(arguments: ["dark", "light"]) func aSelectedFoldedHeaderTakesOneCoatOfItsGlass(_ look: String) throws {
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        defer {
            subject.hostView.window?.close()
            NSApp.appearance = nil
        }
        // The stills' order: the light pass selects a workspace of the top group, the dark pass folds that group.
        ListBenchAppearance.begin("light")
        _ = ListBenchAppearance.settle("light", view: subject.hostView)
        let list = subject.list
        try SidebarMetalStuckFoldTests.settleHost(subject)
        SidebarMetalList.force(list, true)
        let metal = try #require(list.metal, "the Metal list did not attach")
        try SidebarMetalStuckFoldTests.settleHost(subject)
        metal.flush()
        for pose in ["groups", "pins", "collapsed", "badges", "selection"] { _ = subject.pose(pose) }
        ListBenchAppearance.begin(look)
        _ = ListBenchAppearance.settle(look, view: subject.hostView)
        for pose in ["groups", "pins", "collapsed"] { _ = subject.pose(pose) }
        try SidebarMetalStuckFoldTests.settleHost(subject)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.5))
        metal.flush()

        let headers = list.displayed.rows.filter { if case .group = $0.key { true } else { false } }
        let top = try #require(headers.first, "no group")
        let plain = try #require(headers.dropFirst().first { $0.isCollapsed == top.isCollapsed }, "no second group like the top one")
        let engine = metal.view.engine
        let now = engine.frame(at: engine.now)
        let topID = SidebarMetalRow.id(top.key)
        let placed = now.rows.filter { $0.id == topID }
        for row in placed {
            let items = row.display.items.map { "\($0.kind) \(Int($0.frame.width))x\(Int($0.frame.height)) a=\(String(format: "%.3f", $0.color.a))" }
            let fading = row.fadingOut.map { "\($0.display.items[$0.item].kind) op=\(String(format: "%.2f", Double($0.opacity)))" }
            print("METALSELCOAT \(look) row y=\(row.origin.y) op=\(row.opacity) index=\(String(describing: row.index)) items=\(items) "
                  + "fading=\(fading) overrides=\(row.overrides.count) clip=\(String(describing: row.clip))")
        }
        print("METALSELCOAT \(look) selected=\(String(describing: list.selectedRowKey)) top=\(top.key) collapsed=\(top.isCollapsed) "
              + "placed=\(placed.count) highlights=\(now.highlights.map { "\($0.kind) \($0.rowID) op=\($0.opacity)" }) motion=\(engine.hasMotion)")
        #expect(list.selectedRowKey == top.key, "the folded group's header does not hold the selection")
        #expect(placed.count == 1, "the frame places \(top.key) \(placed.count) times")
        #expect(placed.allSatisfy { $0.fadingOut.isEmpty }, "the header still fades an earlier layout's primitives out")

        // The frame as drawn: the selected header's bar takes the same coat as an unselected header's like it.
        let image = try #require(metal.view.surface.renderImage(now), "the Metal list rendered no image")
        let scale = Double(image.height) / max(1, Double(now.viewportSize.height))
        func middle(_ row: SidebarRow) -> [Int] {
            guard let at = now.rows.first(where: { $0.id == SidebarMetalRow.id(row.key) }) else { return [] }
            return SidebarListBenchSubject.pixel(image, x: Int(100 * scale), y: Int((Double(at.origin.y) + Double(at.display.height) / 2) * scale))
        }
        let topPixel = middle(top), plainPixel = middle(plain)
        print("METALSELCOAT \(look) pixel top=\(topPixel) plain(\(plain.key))=\(plainPixel)")
        #expect(topPixel.count == 4 && plainPixel.count == 4 && abs(topPixel[3] - plainPixel[3]) <= 8,
                "the selected header's bar alpha \(topPixel) against an unselected header's \(plainPixel)")

        // Nothing of the list, which sits over the Metal canvas, paints over the header's middle: no row view, no stray
        // layer (the sidebar's own glass under the canvas is the backdrop both lists draw on).
        let point = list.convert(CGPoint(x: 100, y: list.frame(for: top).midY), to: nil)
        let painters = Self.painters(at: point, in: list, skipping: [metal.canvas, metal.shelf])
        print("METALSELCOAT \(look) painters=\(painters)")
        #expect(painters.isEmpty, "layers paint over the header the Metal list draws: \(painters)")
    }

    /// The shown layers under `point` (window coordinates) that paint a fill or contents, outside `skipping`.
    static func painters(at point: CGPoint, in root: NSView, skipping: [NSView]) -> [String] {
        var found: [String] = []
        var pending: [NSView] = [root]
        while let view = pending.popLast() {
            if view.isHidden || view.alphaValue == 0 || skipping.contains(where: { $0 === view }) { continue }
            if let layer = view.layer, !(view is NSScrollView), !(view is NSClipView) {
                found += paints(layer, view: view, at: view.convert(point, from: nil))
            }
            pending.append(contentsOf: view.subviews)
        }
        return found
    }

    private static func paints(_ layer: CALayer, view: NSView, at point: CGPoint, depth: Int = 0) -> [String] {
        guard !layer.isHidden, layer.opacity > 0, depth < 12 else { return [] }
        var found: [String] = []
        let local = view.layer === layer ? point : layer.convert(point, from: view.layer)
        if layer.bounds.contains(local), layer.contents != nil || (layer.backgroundColor?.alpha ?? 0) > 0 {
            found.append("\(type(of: view)) \(type(of: layer)) \(layer.name ?? "-") bg=\(layer.backgroundColor?.alpha ?? 0) frame=\(layer.frame)")
        }
        let viewLayers = Set(view.subviews.compactMap { $0.layer.map(ObjectIdentifier.init) })
        for sub in layer.sublayers ?? [] where !viewLayers.contains(ObjectIdentifier(sub)) {
            found += paints(sub, view: view, at: point, depth: depth + 1)
        }
        return found
    }
}
