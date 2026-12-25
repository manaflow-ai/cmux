import AppKit
import CmuxNextDesignTokens
import CmuxNextTestSupport
import CmuxTheme
@testable import CmuxNextDesign
import Testing

/// One shared Liquid Glass look for toasts, dialogs and the sidebar's bottom-left cards (user,
/// 2026-10-20, after Rex): neutral gray glass, a soft top-lit rim, continuous corners, correct in
/// light and dark; opaque under Reduce Transparency.
@MainActor
@Suite(.closesItsWindows)
struct FloatingGlassStyleTests {
    private static func reduceTransparency(_ on: Bool) -> ReduceTransparency {
        ReduceTransparency(system: { on }, changes: NotificationCenter())
    }

    /// The look's veil is gray (the toast paints it in the theme's tint, ``Palette/veil(of:)``),
    /// and the rim is brighter at the top than the bottom.
    @Test(arguments: [false, true])
    func theLookIsNeutralWithATopLitRim(isDark: Bool) {
        for style in [FloatingGlassStyle.toast, .dialog, .card] {
            let look = style.look(isDark: isDark)
            #expect(look.veil.alpha > 0 && look.veil.alpha < 1)
            #expect(look.rimTop.alpha > look.rimBottom.alpha)
            #expect(look.rimTop.alpha > 0)
        }
        // Dark glass is a dark veil, light glass a light one.
        let toast = FloatingGlassStyle.toast.look(isDark: isDark)
        #expect(isDark ? toast.veil.white < 0.5 : toast.veil.white > 0.5)
    }

    /// The confirm dialog's card (the sheet glass the dialog drawing puts under the overlay page)
    /// uses the same neutral glass; its rim draws unless the picked variant is Apple's Liquid Glass with
    /// its own edge (``OverlayGlassVariant``).
    @Test func theDialogUsesTheSharedGlass() throws {
        let surface = Glass.makeSurface(.sheet, content: NSView())
        #expect(surface.tone == .neutral)
        let ownEdge = surface.material == .liquidGlass && OverlayGlassVariant.picked == .appKitRegular
        if surface.material != .opaque { #expect((surface.rimView != nil) == !ownEdge) }
    }

    /// The sidebar's bottom-left cards (tips, Update Ready, Now Playing) take the theme's glass
    /// tint by default at the card veil's opacity and draw the rim, not unthemed gray or a flat fill.
    @Test func theSidebarCardDrawsTheThemedVeilAndRimByDefault() throws {
        let scope = ThemeScope(level: .room)
        let input = ThemeInput(background: ThemeRGB(hex: 0x2B1650), foreground: ThemeRGB(hex: 0xF4E3FF))
        scope.setOverride(try #require(ThemeSpec("Card Purple")), input: input, animated: false)
        let card = CardSurfaceView(reduceTransparency: Self.reduceTransparency(false))
        #expect(card.takesThemeTint)
        card.frame = NSRect(x: 0, y: 0, width: 200, height: 60)
        scope.root(card)
        card.updateLayer()
        #expect(card.rimView != nil)
        let fill = try #require(card.layer?.backgroundColor.flatMap { NSColor(cgColor: $0)?.usingColorSpace(.sRGB) })
        let veil = FloatingGlassStyle.card.look(isDark: card.themeTokens.isDark).veil
        let tint = try #require(scope.perform { Palette.glassTint }.usingColorSpace(.sRGB))
        #expect(abs(fill.alphaComponent - veil.alpha) < 0.02)
        #expect(abs(fill.redComponent - tint.redComponent) < 0.01 && abs(fill.greenComponent - tint.greenComponent) < 0.01
                && abs(fill.blueComponent - tint.blueComponent) < 0.01)
        #expect(fill.blueComponent - fill.greenComponent > 0.1, "CardSurfaceView fill \(fill) is flat gray, not themed")
    }

    /// `Glass.makePanel(level:)` keeps its tint live across mounting into a room theme and live
    /// theme switches, rather than freezing the startup tint at creation; an explicit `tintColor`
    /// setter still overrides it.
    @Test func makePanelRefreshesItsThemeTintAcrossThemeSwitches() throws {
        let panel = Glass.makePanel(level: .chrome)
        #expect(panel.themeTintLevel == .chrome)

        let scope = ThemeScope(level: .room)
        let purple = ThemeInput(background: ThemeRGB(hex: 0x2B1650), foreground: ThemeRGB(hex: 0xF4E3FF))
        scope.setOverride(try #require(ThemeSpec("Glass Purple")), input: purple, animated: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 40),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = panel
        scope.adopt(window)
        panel.viewDidChangeEffectiveAppearance()

        let expectedPurple = try #require(scope.perform { GlassLevel.chrome.tint(Palette.glassTint) }.usingColorSpace(.sRGB))
        let drawnPurple = try #require(panel.tintColor?.usingColorSpace(.sRGB))
        #expect(abs(drawnPurple.redComponent - expectedPurple.redComponent) < 0.01
                && abs(drawnPurple.greenComponent - expectedPurple.greenComponent) < 0.01
                && abs(drawnPurple.blueComponent - expectedPurple.blueComponent) < 0.01)

        let teal = ThemeInput(background: ThemeRGB(hex: 0x0E3A2F), foreground: ThemeRGB(hex: 0xE2FFF6))
        scope.setOverride(try #require(ThemeSpec("Glass Teal")), input: teal, animated: false)
        panel.viewDidChangeEffectiveAppearance()
        let expectedTeal = try #require(scope.perform { GlassLevel.chrome.tint(Palette.glassTint) }.usingColorSpace(.sRGB))
        let drawnTeal = try #require(panel.tintColor?.usingColorSpace(.sRGB))
        #expect(abs(drawnTeal.redComponent - expectedTeal.redComponent) < 0.01
                && abs(drawnTeal.greenComponent - expectedTeal.greenComponent) < 0.01
                && abs(drawnTeal.blueComponent - expectedTeal.blueComponent) < 0.01)

        panel.tintColor = .systemPink
        #expect(panel.themeTintLevel == nil)
        #expect(panel.tintColor == .systemPink)
    }
}
