import AppKit
@testable import CmuxNextApps
import Testing

@MainActor
@Suite(.serialized)
struct AppSceneZStackNSViewCacheTests {
    private func boxNode(width: Double, height: Double, position: AppJSON? = nil) -> AppSceneNode {
        var props: [String: AppJSON] = [
            "frame": .object(["width": .number(width), "height": .number(height)])
        ]
        if let position { props["position"] = position }
        return AppSceneNode(type: .rectangle, props: props)
    }

    @Test func positionCacheAndFrameGuardsSkipRedundantWork() {
        let zstack = AppSceneZStackNSView(id: "z", node: AppSceneNode(type: .zStack))
        var parseCount = 0
        var frameWrites = 0
        zstack.onParsePosition = { parseCount += 1 }
        zstack.onChildFrameWrite = { frameWrites += 1 }

        let base = AppSceneShapeNSView(id: "base", node: boxNode(width: 200, height: 100))
        let overlayPos: AppJSON = .object(["x": .number(0.25), "y": .number(0.5), "unit": .string("fraction")])
        let overlay = AppSceneShapeNSView(id: "overlay", node: boxNode(width: 40, height: 20, position: overlayPos))
        zstack.setChildren([base, overlay])

        // Sizing reads parse each child's position once and reuse it across width, height, and layout.
        #expect(zstack.contentNaturalWidth == 200)
        #expect(zstack.contentHeight(width: 200) == 100)
        #expect(parseCount == 2)

        let rect = CGRect(x: 0, y: 0, width: 200, height: 100)
        zstack.layoutContent(in: rect)
        #expect(parseCount == 2)
        #expect(frameWrites == 2)
        #expect(base.frame == CGRect(x: 0, y: 0, width: 200, height: 100))
        #expect(overlay.frame == CGRect(x: 30, y: 40, width: 40, height: 20))

        // Repeat layout at the same rect performs zero position parses and zero frame writes.
        zstack.layoutContent(in: rect)
        #expect(parseCount == 2)
        #expect(frameWrites == 2)

        // Updating only the overlay's position re-parses and writes only the overlay's frame.
        let movedPos: AppJSON = .object(["x": .number(0.75), "y": .number(0.5), "unit": .string("fraction")])
        overlay.configure(boxNode(width: 40, height: 20, position: movedPos))
        zstack.layoutContent(in: rect)
        #expect(parseCount == 3)
        #expect(frameWrites == 3)
        #expect(overlay.frame == CGRect(x: 130, y: 40, width: 40, height: 20))

        // External frame drift on base is detected and repaired.
        base.frame = .zero
        zstack.layoutContent(in: rect)
        #expect(frameWrites == 4)
        #expect(base.frame == CGRect(x: 0, y: 0, width: 200, height: 100))
    }
}
