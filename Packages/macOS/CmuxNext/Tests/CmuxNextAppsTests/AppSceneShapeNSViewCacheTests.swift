import AppKit
@testable import CmuxNextApps
import CmuxNextDesign
import Testing

@MainActor
@Suite
struct AppSceneShapeNSViewCacheTests {
    private static let light = ThemeInput(
        background: ThemeRGB(hex: 0xF5F5F7),
        foreground: ThemeRGB(hex: 0x1D1D1F)
    )
    private static let dark = ThemeInput(
        background: ThemeRGB(hex: 0x1E1E1E),
        foreground: ThemeRGB(hex: 0xE5E5E7)
    )

    @Test func layoutAndPaintCacheAcrossRepeatedPassesAndRefreshOnThemeChange() {
        let node = AppSceneNode(type: .roundedRectangle, props: ["size": .number(32), "cornerRadius": .number(6)])
        let view = AppSceneShapeNSView(id: "shape-1", node: node)
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: Self.light, animated: false)
        scope.root(view)

        view.frame = NSRect(x: 0, y: 0, width: 40, height: 40)
        view.layout()
        view.updateLayer()
        #expect(view.layoutApplyCount == 1)
        #expect(view.paintApplyCount == 1)

        view.layout()
        view.updateLayer()
        #expect(view.layoutApplyCount == 1)
        #expect(view.paintApplyCount == 1)

        scope.setOverride(ThemeSpec("dark"), input: Self.dark, animated: false)
        view.updateLayer()
        #expect(view.paintApplyCount == 2)

        view.frame = NSRect(x: 0, y: 0, width: 56, height: 56)
        view.layout()
        #expect(view.layoutApplyCount == 2)
    }

    @Test func themeTokenizedGradientFillWithHexStrokeRefreshesOnThemeChange() {
        let gradientFill: AppJSON = .object([
            "linear": .object([
                "colors": .array([.string("primary"), .string("secondary")])
            ])
        ])
        let node = AppSceneNode(
            type: .roundedRectangle,
            props: [
                "size": .number(32),
                "cornerRadius": .number(6),
                "stroke": .string("#808080"),
                "fill": gradientFill,
            ]
        )
        let view = AppSceneShapeNSView(id: "shape-grad", node: node)
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: Self.light, animated: false)
        scope.root(view)

        view.frame = NSRect(x: 0, y: 0, width: 40, height: 40)
        view.layout()
        view.updateLayer()
        #expect(view.paintApplyCount == 1)

        view.updateLayer()
        #expect(view.paintApplyCount == 1)

        scope.setOverride(ThemeSpec("dark"), input: Self.dark, animated: false)
        view.updateLayer()
        #expect(view.paintApplyCount == 2)
    }
}
