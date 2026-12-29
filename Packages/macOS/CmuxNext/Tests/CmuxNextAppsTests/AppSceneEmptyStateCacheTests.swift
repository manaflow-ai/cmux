import AppKit
@testable import CmuxNextApps
import CmuxNextDesign
import Testing

@MainActor @Suite struct AppSceneEmptyStateCacheTests {
    @Test func cachesGlyphResolutionWrappedHeightsAndPaintColors() {
        let initial = AppSceneNode(type: .emptyState, props: [
            "symbol": "tray",
            "title": "Nothing here",
            "message": "Items will show up when ready.",
        ])
        let view = AppSceneEmptyStateNSView(id: "empty-1", node: initial)
        var glyphResolutions = 0
        var heightMeasures = 0
        var paints = 0
        view.resolveGlyph = { _, side in
            glyphResolutions += 1
            return NSImage(size: NSSize(width: side, height: side))
        }
        view.measureWrappedHeight = { label, width in
            heightMeasures += 1
            return ceil(label.size(forWidth: width).height)
        }
        view.onPaint = { paints += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        view.configure(initial)
        #expect(glyphResolutions == 1)

        view.configure(initial)
        #expect(glyphResolutions == 1)

        _ = view.contentHeight(width: 240)
        view.layoutContent(in: CGRect(x: 0, y: 0, width: 240, height: 160))
        #expect(heightMeasures == 2)

        let updated = AppSceneNode(type: .emptyState, props: [
            "symbol": "sparkles",
            "title": "All caught up",
            "message": "Items will show up when ready.",
        ])
        view.configure(updated)
        #expect(glyphResolutions == 2)
        _ = view.contentHeight(width: 240)
        #expect(heightMeasures == 3)

        view.paint()
        let afterLight = paints
        view.paint()
        #expect(paints == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.paint()
        #expect(paints > afterLight)
    }
}
