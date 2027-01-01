import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextLayout
import Testing

@Suite("DropOverlayLightRenderers cache")
@MainActor
struct DropOverlayLightRenderersCacheTests {
    @Test func skipsIdenticalGeometryAndThemeUpdates() {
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

        let edge = EdgeGlowRenderer()
        let dim = DimOthersRenderer()
        host.addSubview(edge.view)
        host.addSubview(dim.view)

        var edgeGeo = 0
        var edgeTheme = 0
        var dimGeo = 0
        var dimTheme = 0
        edge.onUpdateGeometry = { edgeGeo += 1 }
        edge.onApplyTheme = { edgeTheme += 1 }
        dim.onUpdateGeometry = { dimGeo += 1 }
        dim.onApplyTheme = { dimTheme += 1 }

        let frame = DropOverlayFrame(
            target: CGRect(x: 0, y: 0, width: 200, height: 300),
            region: CGRect(x: 0, y: 0, width: 400, height: 300),
            zone: .left,
            bounds: CGRect(x: 0, y: 0, width: 400, height: 300),
            cornerRadius: 8,
            label: "",
            showsLabel: false
        )
        edge.update(frame)
        edge.update(frame)
        dim.update(frame)
        dim.update(frame)
        #expect(edgeGeo == 1)
        #expect(dimGeo == 1)

        var resized = frame
        resized.target = CGRect(x: 0, y: 0, width: 240, height: 300)
        edge.update(resized)
        dim.update(resized)
        #expect(edgeGeo == 2)
        #expect(dimGeo == 2)

        edge.applyTheme()
        edge.applyTheme()
        dim.applyTheme()
        dim.applyTheme()
        #expect(edgeTheme == 1)
        #expect(dimTheme == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        edge.applyTheme()
        dim.applyTheme()
        #expect(edgeTheme == 2)
        #expect(dimTheme == 2)
    }
}
