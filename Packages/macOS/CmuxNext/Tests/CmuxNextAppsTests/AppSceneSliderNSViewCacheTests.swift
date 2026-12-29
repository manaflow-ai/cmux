import AppKit
@testable import CmuxNextApps
import CmuxNextDesign
import Testing

@MainActor
@Suite
struct AppSceneSliderNSViewCacheTests {
    private static let light = ThemeInput(
        background: ThemeRGB(hex: 0xF5F5F7),
        foreground: ThemeRGB(hex: 0x1D1D1F)
    )
    private static let dark = ThemeInput(
        background: ThemeRGB(hex: 0x1E1E1E),
        foreground: ThemeRGB(hex: 0xE5E5E7)
    )

    @Test func heightLayoutAndPaintCacheAcrossRepeatedPasses() {
        let node = AppSceneNode(type: .slider, props: ["min": .number(0), "max": .number(10), "value": .number(5)])
        let view = AppSceneSliderNSView(id: "slider-1", node: node)
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: Self.light, animated: false)
        scope.root(view)

        var heightMeasures = 0
        view.measureSliderHeight = { _ in
            heightMeasures += 1
            return 20
        }

        view.frame = NSRect(x: 0, y: 0, width: 160, height: 24)
        _ = view.contentHeight(width: 160)
        view.layout()
        view.updateLayer()
        #expect(heightMeasures == 1)
        #expect(view.layoutApplyCount == 1)
        #expect(view.paintApplyCount == 1)

        _ = view.contentHeight(width: 160)
        view.layout()
        view.updateLayer()
        #expect(heightMeasures == 1)
        #expect(view.layoutApplyCount == 1)
        #expect(view.paintApplyCount == 1)

        scope.setOverride(ThemeSpec("dark"), input: Self.dark, animated: false)
        view.updateLayer()
        #expect(view.paintApplyCount == 2)
    }
}
