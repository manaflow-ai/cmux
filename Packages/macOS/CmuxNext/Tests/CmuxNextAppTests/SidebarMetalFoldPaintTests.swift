import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import Testing

/// The bench stills' `collapsed` dark pose, reached as the stills reach it (every light pose, then dark `groups`, `pins`,
/// `collapsed`): the top group folded while one of its workspaces is selected, so its header holds the selection. On
/// cmux23 its glass bar showed (63,124,181) on the Metal list against (52,92,129) on the row views, every other header
/// equal. Prints each colored layer of the top two headers as each list paints them (`METALFOLDPAINT`), the row views'
/// own and the Metal templates', and fails when the two differ.
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalFoldPaintTests {
    @Test func aFoldedHeaderHoldingTheSelectionPaintsAsItsView() throws {
        let old = try paints(metal: false)
        let metal = try paints(metal: true)
        for (key, paint) in old.sorted(by: { $0.key < $1.key }) {
            print("METALFOLDPAINT \(key) old   \(paint)")
            print("METALFOLDPAINT \(key) metal \(metal[key] ?? "none")")
        }
        #expect(!old.isEmpty, "the row views painted no header")
        for (key, paint) in old { #expect(metal[key] == paint, "\(key) paints differently on the Metal list") }
    }

    /// The top two group headers' paint after the stills' poses, keyed by row: the list's own views, or the Metal list's
    /// templates once a frame drew them.
    private func paints(metal useMetal: Bool) throws -> [String: String] {
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        defer {
            subject.hostView.window?.close()
            SidebarMetalList.force(subject.list, false)
            NSApp.appearance = nil
        }
        let list = subject.list
        try SidebarMetalStuckFoldTests.settleHost(subject)
        SidebarMetalList.force(list, useMetal)
        if useMetal { _ = try #require(list.metal, "the Metal list did not attach") }
        let passes: [(look: String, poses: [String])] = [
            ("light", SidebarListBenchSubject.poses), ("dark", ["groups", "pins", "collapsed"]),
        ]
        for pass in passes {
            ListBenchAppearance.begin(pass.look)
            _ = ListBenchAppearance.settle(pass.look, view: subject.hostView)
            for pose in pass.poses {
                _ = subject.pose(pose)
                try SidebarMetalStuckFoldTests.settleHost(subject)
                list.metal?.flush()
                _ = list.metal?.view.surface.renderImage()
            }
        }
        let headers = list.displayed.rows.filter { if case .group = $0.key { true } else { false } }.prefix(2)
        var found: [String: String] = [:]
        for row in headers {
            let view: SidebarRowView?
            if let metal = list.metal { view = metal.templates.existing(row.key) } else { view = list.rowViews[row.key] }
            guard let view else { continue }
            // A test host may never display the window: paint the view as AppKit would before reading its layers.
            if list.metal == nil { SidebarMetalList.settle(view) }
            let header = view as? GroupHeaderRowView
            let state = "selected=\(view.isSelected) hovered=\(view.isHovered) drop=\(header?.isDropTarget ?? false) "
                + "fades=\(view.fadesNextFill) appearance=\(view.effectiveAppearance.name.rawValue)"
            found["\(row.key)"] = state + " " + Self.colors(view.layer, depth: 0).joined(separator: " ")
            if let metal = list.metal {
                let id = SidebarMetalRow.id(row.key)
                for placed in metal.view.engine.lastFrame.rows where placed.id == id {
                    let items = placed.display.items.map { item in
                        let c = item.color
                        return "\(item.kind)(\(Int(item.frame.minX)),\(Int(item.frame.minY)),\(Int(item.frame.width))x\(Int(item.frame.height)) "
                            + String(format: "%.3f,%.3f,%.3f,%.3f", c.r, c.g, c.b, c.a) + " r\(item.radius))"
                    }
                    print("METALFOLDITEMS \(row.key) y=\(placed.origin.y) \(items.joined(separator: " "))")
                }
            }
        }
        return found
    }

    /// Every layer under `layer` that paints a color: its depth, class, color and opacity.
    static func colors(_ layer: CALayer?, depth: Int) -> [String] {
        guard let layer, depth < 6, !layer.isHidden || depth == 0 else { return [] }
        var found: [String] = []
        if let color = layer.backgroundColor, color.alpha > 0 {
            let srgb = CGColorSpace(name: CGColorSpace.sRGB).flatMap { color.converted(to: $0, intent: .defaultIntent, options: nil) }
            let parts = (srgb ?? color).components?.map { String(format: "%.3f", $0) }.joined(separator: ",") ?? "?"
            found.append("\(depth):\(type(of: layer))[\(parts)]@\(layer.opacity)")
        }
        for child in layer.sublayers ?? [] { found += colors(child, depth: depth + 1) }
        return found
    }
}
