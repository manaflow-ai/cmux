import AppKit
@testable import CmuxNextApps
import CmuxNextDesign
import Testing

@MainActor @Suite struct AppSceneStackAndTextFastPathTests {
    @Test func sceneTextCachesNaturalWidthAndHeightUntilInputsChange() throws {
        let node = AppSceneNode(type: .text, props: [
            "text": .string("120Hz cached scene text"),
            "font": .string("body"),
        ])
        let view = AppSceneTextNSView(id: "t-cache", node: node)
        view.configure(node)

        let width1 = try #require(view.contentNaturalWidth)
        let widthCache1 = try #require(view.cachedNaturalWidth)
        #expect(widthCache1.width == width1)
        #expect(view.contentNaturalWidth == width1)
        #expect(view.cachedNaturalWidth?.key == widthCache1.key)

        let height1 = view.contentHeight(width: 120)
        let heightCache1 = try #require(view.cachedHeight)
        #expect(heightCache1.height == height1)
        #expect(view.contentHeight(width: 120) == height1)
        #expect(view.cachedHeight?.key == heightCache1.key)

        let updated = AppSceneNode(type: .text, props: [
            "text": .string("Updated longer 120Hz cached scene text"),
            "font": .string("body"),
        ])
        view.configure(updated)
        #expect(view.cachedNaturalWidth == nil)
        #expect(view.cachedHeight == nil)
        let width2 = try #require(view.contentNaturalWidth)
        #expect(width2 > width1)
    }

    @Test func stackHorizontalAndVerticalLayoutMatchExpectedGeometry() {
        let model = AppSceneModel()
        model.apply([
            .create(id: "root", type: "VStack", props: ["spacing": 4]),
            .create(id: "row", type: "HStack", props: ["spacing": 8, "alignment": "firstTextBaseline"]),
            .create(id: "a", type: "Text", props: ["text": "Alpha", "font": "body"]),
            .create(id: "gap", type: "Spacer", props: [:]),
            .create(id: "b", type: "Text", props: ["text": "Beta", "font": "caption"]),
            .create(id: "footer", type: "Text", props: ["text": "Footer", "font": "caption"]),
            .children(id: "row", children: ["a", "gap", "b"]),
            .children(id: "root", children: ["row", "footer"]),
            .root(id: "root"),
        ])
        let hosting = AppSceneHostingView(model: model, bundleDirectory: nil)
        hosting.frame = NSRect(x: 0, y: 0, width: 280, height: 120)
        hosting.layoutSubtreeIfNeeded()
        let firstSnapshot = hosting.subviews.map(\.frame)
        hosting.needsLayout = true
        hosting.layoutSubtreeIfNeeded()
        #expect(hosting.subviews.map(\.frame) == firstSnapshot)
    }
}
