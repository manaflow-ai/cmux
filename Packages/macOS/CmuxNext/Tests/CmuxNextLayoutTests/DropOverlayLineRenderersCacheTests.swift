import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextLayout
import Testing

@Suite("DropOverlayLineRenderers cache")
@MainActor
struct DropOverlayLineRenderersCacheTests {
    @Test func skipsIdenticalGeometryAndThemeUpdatesForLineAndStrokeRenderers() {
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

        let insertion = InsertionLineRenderer()
        let stroke = StrokeRenderer(style: .dashed)
        host.addSubview(insertion.view)
        host.addSubview(stroke.view)

        var insertionGeo = 0
        var insertionTheme = 0
        var strokeGeo = 0
        var strokeTheme = 0
        insertion.onUpdateGeometry = { insertionGeo += 1 }
        insertion.onApplyTheme = { insertionTheme += 1 }
        stroke.onUpdateGeometry = { strokeGeo += 1 }
        stroke.onApplyTheme = { strokeTheme += 1 }

        let frame = DropOverlayFrame(
            target: CGRect(x: 0, y: 0, width: 200, height: 300),
            region: CGRect(x: 0, y: 0, width: 400, height: 300),
            zone: .left,
            bounds: CGRect(x: 0, y: 0, width: 400, height: 300),
            cornerRadius: 8,
            label: "",
            showsLabel: false
        )
        insertion.update(frame)
        insertion.update(frame)
        stroke.update(frame)
        stroke.update(frame)
        #expect(insertionGeo == 1)
        #expect(strokeGeo == 1)

        var resized = frame
        resized.target = CGRect(x: 0, y: 0, width: 260, height: 300)
        insertion.update(resized)
        stroke.update(resized)
        #expect(insertionGeo == 2)
        #expect(strokeGeo == 2)

        insertion.applyTheme()
        insertion.applyTheme()
        stroke.applyTheme()
        stroke.applyTheme()
        #expect(insertionTheme == 1)
        #expect(strokeTheme == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        insertion.applyTheme()
        stroke.applyTheme()
        #expect(insertionTheme == 2)
        #expect(strokeTheme == 2)
    }
}
