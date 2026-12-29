import AppKit
@testable import CmuxNextApps
import Testing

@MainActor @Suite("AppSceneTextFieldNSView single-line height cache")
struct AppSceneTextFieldHeightCacheTests {
    @Test("shares cached field height between contentHeight(width:) and layoutContent(in:)")
    func cachesFieldHeightAcrossMeasureAndLayout() throws {
        let node = AppSceneNode(type: .textField, props: ["placeholder": .string("Filter"), "text": .string("hello")])
        let view = AppSceneTextFieldNSView(id: "f1", node: node)
        view.configure(node)
        let h = view.contentHeight(width: 240)
        let first = try #require(view.cachedFieldHeight)
        #expect(h >= 18)

        view.frame = NSRect(x: 0, y: 0, width: 240, height: h)
        view.layoutContent(in: view.bounds)
        let second = try #require(view.cachedFieldHeight)
        #expect(second.key == first.key && second.height == first.height)
    }
}
