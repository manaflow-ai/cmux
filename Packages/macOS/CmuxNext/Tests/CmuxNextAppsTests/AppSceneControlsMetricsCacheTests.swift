import AppKit
@testable import CmuxNextApps
import Testing

/// Verifies backing-scale-aware text metric caching across sizing and layout in ``AppSceneButtonNSView``,
/// ``AppSceneToggleNSView``, and ``AppSceneMenuNSView``.
@MainActor @Suite struct AppSceneControlsMetricsCacheTests {
    @Test func buttonCachesTitleSizeAcrossSizingAndLayout() throws {
        let node = AppSceneNode(type: .button, props: ["title": .string("Run")])
        let button = AppSceneButtonNSView(id: "btn", node: node)
        button.configure(node)

        let width = try #require(button.contentNaturalWidth)
        let first = try #require(button.cachedTitleSize)
        #expect(width > 0)
        #expect(first.key.text == "Run")

        _ = button.contentHeight(width: width)
        button.layoutContent(in: CGRect(x: 0, y: 0, width: width, height: 28))
        #expect(button.cachedTitleSize?.key == first.key)
        #expect(button.cachedTitleSize?.size == first.size)

        let updated = AppSceneNode(type: .button, props: ["title": .string("Run all checks")])
        button.configure(updated)
        let wider = try #require(button.contentNaturalWidth)
        #expect(wider > width)
        #expect(button.cachedTitleSize?.key.text == "Run all checks")
    }

    @Test func toggleCachesLabelHeightAndSkipsHiddenLabel() throws {
        let hiddenNode = AppSceneNode(type: .toggle, props: ["value": .bool(true)])
        let toggle = AppSceneToggleNSView(id: "tog", node: hiddenNode)
        toggle.configure(hiddenNode)
        toggle.layoutContent(in: CGRect(x: 0, y: 0, width: 160, height: 24))
        #expect(toggle.cachedLabelHeight == nil)

        let labeled = AppSceneNode(type: .toggle, props: ["label": .string("Auto-sync"), "value": .bool(true)])
        toggle.configure(labeled)
        _ = toggle.contentHeight(width: 160)
        let first = try #require(toggle.cachedLabelHeight)
        #expect(first.height > 0)

        toggle.layoutContent(in: CGRect(x: 0, y: 0, width: 160, height: 24))
        #expect(toggle.cachedLabelHeight?.key == first.key)
        #expect(toggle.cachedLabelHeight?.height == first.height)
    }

    @Test func menuCachesTitleSizeAcrossSizingAndLayout() throws {
        let node = AppSceneNode(type: .menu, props: ["title": .string("Actions")])
        let menu = AppSceneMenuNSView(id: "menu", node: node)
        menu.configure(node)

        let width = try #require(menu.contentNaturalWidth)
        let first = try #require(menu.cachedTitleSize)
        #expect(width > 0)
        #expect(first.key.text == "Actions")

        _ = menu.contentHeight(width: width)
        menu.layoutContent(in: CGRect(x: 0, y: 0, width: width, height: 28))
        #expect(menu.cachedTitleSize?.key == first.key)
        #expect(menu.cachedTitleSize?.size == first.size)
    }
}
