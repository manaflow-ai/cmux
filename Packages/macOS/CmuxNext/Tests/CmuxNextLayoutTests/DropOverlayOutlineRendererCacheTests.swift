import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextLayout
import Testing

@Suite("DropOverlayOutlineRenderer cache")
@MainActor
struct DropOverlayOutlineRendererCacheTests {
    @Test func skipsDuplicateThemeCompanionsAndChipWorkAndRefreshesOnThemeSwitch() {
        let light = ThemeInput(
            background: ThemeRGB(hex: 0xF7F7F7),
            foreground: ThemeRGB(hex: 0x111111)
        )
        let dark = ThemeInput(
            background: ThemeRGB(hex: 0x151518),
            foreground: ThemeRGB(hex: 0xF2F2F4)
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(host)

        let renderer = OutlineRenderer()
        host.addSubview(renderer.view)

        var themes = 0
        var companions = 0
        var chips = 0
        renderer.onApplyTheme = { themes += 1 }
        renderer.onPlaceCompanions = { companions += 1 }
        renderer.onPlaceChip = { chips += 1 }

        let frame = DropOverlayFrame(
            target: CGRect(x: 0, y: 0, width: 200, height: 300),
            region: CGRect(x: 0, y: 0, width: 400, height: 300),
            zone: .left,
            bounds: CGRect(x: 0, y: 0, width: 400, height: 300),
            cornerRadius: 8,
            label: "Split Left",
            showsLabel: true,
            refused: false,
            animated: false,
            fills: true,
            companions: [CGRect(x: 200, y: 0, width: 200, height: 300)]
        )
        renderer.update(frame)
        let afterFirstTheme = themes
        renderer.update(frame)
        renderer.applyTheme()
        #expect(companions == 1)
        #expect(chips == 1)
        #expect(themes == afterFirstTheme)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        renderer.applyTheme()
        #expect(themes == afterFirstTheme + 1)

        let beforeHideThemes = themes
        renderer.hide(animated: false)
        renderer.update(frame)
        #expect(themes == beforeHideThemes + 1)
        renderer.update(frame)
        #expect(themes == beforeHideThemes + 1)
    }
}
