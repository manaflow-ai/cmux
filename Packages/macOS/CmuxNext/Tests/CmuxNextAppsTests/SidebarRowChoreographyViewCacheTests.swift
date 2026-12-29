import AppKit
@testable import CmuxNextApps
import CmuxNextDesign
import Testing

@MainActor
struct SidebarRowChoreographyViewCacheTests {
    private static let sampleDocument = """
    {"$schema":"cmux.particles/1","particle":{"shape":"circle","size":4,"color":"primary","max":2},"phases":{"lone":{"duration":400,"ease":"easeInOut","frames":[{"at":0,"dots":[[0,0,0.5]]},{"at":1,"dots":[[0,0,0.5]]}]}},"triggers":{"cycle":["lone"]}}
    """

    @Test func skipsRedundantGlyphLayoutAndPaintUntilBoundsOrThemeChange() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(host)

        let view = SidebarRowChoreographyView()
        view.frame = NSRect(x: 0, y: 0, width: 16, height: 16)
        host.addSubview(view)

        view.play(SidebarRowGlyph(document: Self.sampleDocument, trigger: "cycle"), animates: false)
        view.layout()
        #expect(view.layoutApplyCount == 1)
        #expect(view.paintApplyCount == 1)

        view.layout()
        #expect(view.layoutApplyCount == 1)
        #expect(view.paintApplyCount == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(view.layoutApplyCount == 1)
        #expect(view.paintApplyCount == 2)

        view.viewDidChangeEffectiveAppearance()
        #expect(view.paintApplyCount == 2)

        view.frame = NSRect(x: 0, y: 0, width: 24, height: 24)
        view.layout()
        #expect(view.layoutApplyCount == 2)
        #expect(view.paintApplyCount == 2)
    }
}
