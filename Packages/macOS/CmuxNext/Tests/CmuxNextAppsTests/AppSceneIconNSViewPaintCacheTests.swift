import AppKit
@testable import CmuxNextApps
import CmuxNextDesign
import Testing

@MainActor
struct AppSceneIconNSViewPaintCacheTests {
    @Test func cachesTemplateTintAndFrameLayoutAcrossThemeSwitches() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 40))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(host)

        let node = AppSceneNode(type: .icon, props: ["symbol": .string("star")])
        let view = AppSceneIconNSView(id: "icon.1", node: node)
        host.addSubview(view)
        view.configure(node)

        view.paint()
        #expect(view.templateTintApplyCount == 1)

        view.paint()
        #expect(view.templateTintApplyCount == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.paint()
        #expect(view.templateTintApplyCount == 2)

        view.paint()
        #expect(view.templateTintApplyCount == 2)

        let rectA = CGRect(x: 0, y: 0, width: 20, height: 20)
        view.layoutContent(in: rectA)
        #expect(view.layoutFrameApplyCount == 1)

        view.layoutContent(in: rectA)
        #expect(view.layoutFrameApplyCount == 1)

        let rectB = CGRect(x: 4, y: 0, width: 20, height: 20)
        view.layoutContent(in: rectB)
        #expect(view.layoutFrameApplyCount == 2)
    }
}
