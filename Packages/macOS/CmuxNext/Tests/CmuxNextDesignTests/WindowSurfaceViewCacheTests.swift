import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct WindowSurfaceViewCacheTests {
    @Test func cachesWindowSurfacePaintAndInvalidatesOnThemeTransparencyAndAppearanceChanges() {
        _ = NSApplication.shared
        var reduced = false
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        defer { window.close() }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.adopt(window)

        let surface = WindowSurfaceView(content: NSView(), activeLook: nil, reduceTransparency: { reduced })
        var paints = 0
        surface.onPaintWindowSurface = { paints += 1 }
        window.contentView = surface

        // Installing contentView triggers viewDidMoveToWindow paint; repeated passes hit cache.
        let initialPaints = paints
        #expect(initialPaints >= 1)
        surface.paintWindowSurface(of: window)
        surface.viewDidChangeEffectiveAppearance()
        #expect(paints == initialPaints)

        // Theme scope switch invalidates cache.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        surface.paintWindowSurface(of: window)
        #expect(paints == initialPaints + 1)
        surface.paintWindowSurface(of: window)
        #expect(paints == initialPaints + 1)

        // Appearance change invalidates cache once.
        window.appearance = NSAppearance(named: .darkAqua)
        surface.paintWindowSurface(of: window)
        #expect(paints == initialPaints + 2)
        surface.paintWindowSurface(of: window)
        #expect(paints == initialPaints + 2)

        // Reduce Transparency toggle invalidates cache when material changes.
        let translucent = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4),
                                     backgroundOpacity: 0.7, backgroundBlur: 20)
        scope.setOverride(ThemeSpec("translucent"), input: translucent, animated: false)
        surface.paintWindowSurface(of: window)
        let beforeReduce = paints
        reduced = true
        surface.paintWindowSurface(of: window)
        #expect(paints == beforeReduce + 1)
        surface.paintWindowSurface(of: window)
        #expect(paints == beforeReduce + 1)
    }
}
