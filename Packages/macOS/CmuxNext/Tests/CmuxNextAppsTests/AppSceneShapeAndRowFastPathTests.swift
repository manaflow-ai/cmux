import AppKit
@testable import CmuxNextApps
import Testing

/// Verifies ``AppSceneShapeNSView`` caches its outline and shadow `CGPath` across unchanged layouts
/// and ``AppSceneRowNSView`` keeps stable subview frames across repeated layout passes.
@MainActor @Suite struct AppSceneShapeAndRowFastPathTests {
    @Test func shapeCachesOutlineAcrossUnchangedLayoutAndInvalidatesOnResize() {
        let node = AppSceneNode(type: .roundedRectangle, props: [
            "cornerRadius": .number(6),
            "stroke": .string("accent"),
            "strokeWidth": .number(2),
        ])
        let view = AppSceneShapeNSView(id: "shape-1", node: node)
        view.layoutContent(in: CGRect(x: 0, y: 0, width: 120, height: 40))
        #expect(view.outlineBuildCount == 1)

        // Repeat layout at identical rect reuses cached CGPath without rebuilding.
        view.layoutContent(in: CGRect(x: 0, y: 0, width: 120, height: 40))
        #expect(view.outlineBuildCount == 1)

        // Resizing invalidates the cache and builds a fresh outline.
        view.layoutContent(in: CGRect(x: 0, y: 0, width: 160, height: 40))
        #expect(view.outlineBuildCount == 2)
    }

    @Test func rowKeepsStableFramesAcrossRepeatedLayout() {
        let node = AppSceneNode(type: .row, props: [
            "title": .string("Build"),
            "subtitle": .string("Running tests"),
            "unread": .bool(true),
        ])
        let row = AppSceneRowNSView(id: "row-1", node: node)
        let rect = CGRect(x: 0, y: 0, width: 260, height: 44)
        row.layoutContent(in: rect)
        let firstFrames = row.subviews.map(\.frame)
        let firstPill = row.pill.frame

        row.layoutContent(in: rect)
        #expect(row.subviews.map(\.frame) == firstFrames)
        #expect(row.pill.frame == firstPill)
    }
}
