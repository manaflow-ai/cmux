import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextLayout
import Testing

@Suite("DropOverlayGlassRenderers cache")
@MainActor
struct DropOverlayGlassRenderersCacheTests {
    @Test func skipsDuplicateGeometryAndThemeUpdatesAcrossGlassRenderers() {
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

        let fill = GlassFillRenderer(style: .glassFill, material: .opaque)
        let outline = GlassOutlineRenderer(material: .opaque)
        let inset = InsetCardRenderer(material: .opaque)
        host.addSubview(fill.view)
        host.addSubview(outline.view)
        host.addSubview(inset.view)

        var fillThemes = 0
        var outlineRings = 0
        var outlineThemes = 0
        var insetGeos = 0
        var insetThemes = 0
        fill.onApplyTheme = { fillThemes += 1 }
        outline.onUpdateRing = { outlineRings += 1 }
        outline.onApplyTheme = { outlineThemes += 1 }
        inset.onUpdateGeometry = { insetGeos += 1 }
        inset.onApplyTheme = { insetThemes += 1 }

        let frame = DropOverlayFrame(
            target: CGRect(x: 0, y: 0, width: 200, height: 300),
            region: CGRect(x: 0, y: 0, width: 400, height: 300),
            zone: .left,
            bounds: CGRect(x: 0, y: 0, width: 400, height: 300),
            cornerRadius: 8,
            label: "Split Left",
            showsLabel: true
        )
        fill.update(frame)
        outline.update(frame)
        outline.update(frame)
        inset.update(frame)
        inset.update(frame)
        #expect(outlineRings == 1)
        #expect(insetGeos == 1)

        var resized = frame
        resized.target = CGRect(x: 0, y: 0, width: 240, height: 300)
        outline.update(resized)
        inset.update(resized)
        #expect(outlineRings == 2)
        #expect(insetGeos == 2)

        fill.applyTheme()
        fill.applyTheme()
        outline.applyTheme()
        outline.applyTheme()
        inset.applyTheme()
        inset.applyTheme()
        #expect(fillThemes == 1)
        #expect(outlineThemes == 1)
        #expect(insetThemes == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        fill.applyTheme()
        outline.applyTheme()
        inset.applyTheme()
        #expect(fillThemes == 2)
        #expect(outlineThemes == 2)
        #expect(insetThemes == 2)
    }
}
