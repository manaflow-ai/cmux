import AppKit
@testable import CmuxNextApps
import Testing

@MainActor @Suite struct AppSceneGlowShadowPathCacheTests {
    @Test func layoutGlowPathReusesShadowPathWhenBoundsAndRadiusMatch() throws {
        let node = AppSceneNode(
            type: .vStack,
            props: [
                "background": .string("surface"),
                "cornerRadius": .number(10),
                "glow": .object(["color": .string("accent"), "radius": .number(12), "opacity": .number(0.5)]),
            ],
            children: []
        )
        let view = AppSceneNodeNSView(id: "glow-card", node: node)
        view.wantsLayer = true
        view.layer?.cornerRadius = 10
        view.frame = NSRect(x: 0, y: 0, width: 120, height: 60)

        view.layoutGlowPath()
        let firstPath = try #require(view.layer?.shadowPath)
        view.layoutGlowPath()
        #expect(view.layer?.shadowPath === firstPath)

        view.frame = NSRect(x: 0, y: 0, width: 160, height: 60)
        view.layoutGlowPath()
        let resizedPath = try #require(view.layer?.shadowPath)
        #expect(resizedPath !== firstPath)
    }
}
