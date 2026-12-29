import AppKit
import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextLayout
import Testing

@MainActor @Suite struct StripScrollbarViewCacheTests {
    @Test func cachesThumbLayoutAndResolvedThemeColorsAcrossSteadyUpdates() {
        let view = StripScrollbarView(hideClock: ContinuousClock())
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var thumbLayouts = 0
        var colorApplies = 0
        view.onLayoutThumb = { thumbLayouts += 1 }
        view.onApplyColors = { colorApplies += 1 }

        let input = StripScrollbarView.Input(
            mode: .always,
            band: CGRect(x: 0, y: 0, width: 400, height: 20),
            offset: 100,
            contentWidth: 1200,
            viewportWidth: 400,
            snaps: [0, 400, 800]
        )

        view.update(input, scrolled: false)
        #expect(view.isShown)
        #expect(thumbLayouts == 1)
        #expect(colorApplies == 1)

        // Repeat update with identical geometry skips thumb CATransaction and color rewrite.
        view.update(input, scrolled: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(thumbLayouts == 1)
        #expect(colorApplies == 1)

        // Scrolling offset moves thumb once without re-resolving unchanged colors.
        var scrolled = input
        scrolled.offset = 300
        view.update(scrolled, scrolled: true)
        #expect(thumbLayouts == 2)
        #expect(colorApplies == 1)

        // Theme switch invalidates ThemeKey once.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == 2)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == 2)
    }

    @Test func deliversOccluderOnceWindowOverlayHostLazilyAttachesAndCachesSteadySyncs() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let view = StripScrollbarView(hideClock: ContinuousClock())
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 20)
        window.contentView?.addSubview(view)

        var syncs = 0
        view.onSyncOccluder = { syncs += 1 }

        let input = StripScrollbarView.Input(
            mode: .always,
            band: CGRect(x: 0, y: 0, width: 400, height: 20),
            offset: 100,
            contentWidth: 1200,
            viewportWidth: 400,
            snaps: [0, 400, 800]
        )
        // Before any WindowOverlayHost exists for `window`, syncOccluder must not latch hasAppliedOccluder.
        view.update(input, scrolled: false)
        view.syncOccluder()
        #expect(syncs == 0)

        // Once a WindowOverlayHost lazily attaches, the next sync delivers the occluder and caches steady calls.
        _ = WindowOverlayHost.host(for: window)
        view.syncOccluder()
        #expect(syncs == 1)
        view.syncOccluder()
        #expect(syncs == 1)

        // Geometry shift updates the occluder once.
        var scrolled = input
        scrolled.offset = 300
        view.update(scrolled, scrolled: true)
        #expect(syncs == 2)
        view.syncOccluder()
        #expect(syncs == 2)
    }
}
