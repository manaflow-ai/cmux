import AppKit
@testable import CmuxNextApps
import CmuxNextDesign
import Testing

@MainActor
@Suite
struct AppSceneProgressNSViewCacheTests {
    private static let light = ThemeInput(
        background: ThemeRGB(hex: 0xF5F5F7),
        foreground: ThemeRGB(hex: 0x1D1D1F)
    )
    private static let dark = ThemeInput(
        background: ThemeRGB(hex: 0x1E1E1E),
        foreground: ThemeRGB(hex: 0xE5E5E7)
    )

    @Test func layoutAndPaintSkipRedundantWorkAndTrackValueChanges() {
        let initial = AppSceneNode(type: .progressView, props: ["value": .number(0.4)])
        let view = AppSceneProgressNSView(id: "progress-1", node: initial)
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: Self.light, animated: false)
        scope.root(view)

        view.frame = NSRect(x: 0, y: 0, width: 120, height: 8)
        view.layout()
        view.updateLayer()
        #expect(view.layoutApplyCount == 1)
        #expect(view.paintApplyCount == 1)

        view.configure(initial)
        view.layout()
        view.updateLayer()
        #expect(view.layoutApplyCount == 1)
        #expect(view.paintApplyCount == 1)

        let updated = AppSceneNode(type: .progressView, props: ["value": .number(0.8)])
        view.configure(updated)
        view.layout()
        #expect(view.layoutApplyCount == 2)

        scope.setOverride(ThemeSpec("dark"), input: Self.dark, animated: false)
        view.updateLayer()
        #expect(view.paintApplyCount == 2)
    }
}
