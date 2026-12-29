import AppKit
@testable import CmuxNextApps
import Testing

@MainActor @Suite struct AppSceneRowAndDecorationsFastPathTests {
    @Test func rowCachesContentPaintStateAndRestoresUnreadDotDrift() throws {
        let baseNode = AppSceneNode(type: .row, props: [
            "title": .string("Build"),
            "subtitle": .string("Passing"),
            "unread": .bool(true),
        ])
        let row = AppSceneRowNSView(id: "row-paint-1", node: baseNode)
        row.configure(baseNode)
        row.paint()
        let initial = try #require(row.appliedContentPaintState)
        #expect(row.unreadDot.backgroundColor == initial.primaryColor)

        // Repeated paint() and pressChanged() with unchanged theme/tint keep content paint state stable.
        row.paint()
        #expect(row.appliedContentPaintState == initial)
        row.pressChanged(false)
        #expect(row.appliedContentPaintState == initial)

        // External layer drift is repaired on the next paint().
        row.unreadDot.backgroundColor = nil
        row.paint()
        #expect(row.unreadDot.backgroundColor == initial.primaryColor)

        // Selecting the row updates icon tint state cleanly.
        let selectedNode = AppSceneNode(type: .row, props: [
            "title": .string("Build"),
            "subtitle": .string("Passing"),
            "unread": .bool(true),
            "selected": .bool(true),
        ])
        row.configure(selectedNode)
        row.paint()
        let selected = try #require(row.appliedContentPaintState)
        #expect(selected != initial)
    }

    @Test func nodeDecorationsPreserveIdentityFastPathAndNonIdentityTransforms() throws {
        let plain = AppSceneNode(type: .roundedRectangle, props: [
            "cornerRadius": .number(8),
            "borderColor": .string("separator"),
            "borderWidth": .number(1),
        ])
        let view = AppSceneNodeNSView(id: "box-1", node: plain)
        view.configure(plain)
        view.frame = NSRect(x: 0, y: 0, width: 120, height: 48)
        view.layoutDecorations()
        #expect(view.layer?.cornerRadius == 8)
        #expect(view.layer?.borderWidth == 1)
        #expect(CATransform3DIsIdentity(try #require(view.layer?.transform)))

        // Repeated identity layout stays identity cleanly.
        view.layoutDecorations()
        #expect(CATransform3DIsIdentity(try #require(view.layer?.transform)))

        // Applying a non-identity rotation updates layer transform.
        let rotated = AppSceneNode(type: .roundedRectangle, props: [
            "cornerRadius": .number(8),
            "rotation": .number(45),
        ])
        view.configure(rotated)
        view.layoutDecorations()
        #expect(!CATransform3DIsIdentity(try #require(view.layer?.transform)))
    }
}
