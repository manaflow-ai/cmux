@testable import CmuxNextDesign
import AppKit
import Testing

/// Window Glass (cx-t2x.6): with the Clear Glass window material, the art turns translucent so the
/// desktop and the windows behind read through it. The tint over it is the Opacity asked for.
@MainActor @Suite struct WindowGlassTests {
    static let work = BackdropSelection.art(.vanGoghStarryNight)

    static func tokens(blur: Int) -> ThemeTokens {
        var input = ThemeInput.ghosttyDefault
        input.backgroundBlur = blur
        return ThemeTokens.derive(from: input)
    }

    @Test func clearGlassMakesTheArtTranslucent() {
        let tokens = Self.tokens(blur: -2)
        let glass = WindowBackdrop(tokens, selection: Self.work)
        #expect(glass.artOpacity == WindowBackdrop.windowGlassArtOpacity)
        #expect(glass.artOpacity < 1)
        #expect(WindowBackdrop(tokens, selection: Self.work, tintOpacity: 0.2).tintOpacity == 0.2)
    }

    /// The art leads while the window glass covers the page behind it (Leo, 2026-11-07: "the point is
    /// to have the art show through and be shown nicely / the desktop ehhh i guess a little"); at 0.55
    /// the desktop was nearly half the picture. Window Glass keeps enough translucency for a little
    /// desktop to show while its 0.85 art opacity still counts as covering the page.
    @Test func theArtLeadsAndTheDesktopShowsALittle() {
        let glass = WindowBackdrop(Self.tokens(blur: -2), selection: Self.work)
        #expect(glass.artOpacity >= 0.8)
        #expect(glass.hidesWhatIsBehind)
    }

    /// A page's glass (the composer, Session Info, menus) refracts Window Glass's art, as it does
    /// opaque art; before, any art under 0.98 left it plain blur, so none of the art came through.
    @Test func pageGlassRefractsWindowGlassArt() {
        let glass = WindowBackdrop(Self.tokens(blur: -2), selection: Self.work)
        #expect(WindowMaterialView.refractsArt(opacity: Float(glass.artOpacity)))
        #expect(WindowMaterialView.refractsArt(opacity: 1))
        #expect(!WindowMaterialView.refractsArt(opacity: 0.5))
    }

    @Test func otherMaterialsAndPlainGlassKeepTheArtOpaque() {
        #expect(WindowBackdrop(Self.tokens(blur: -1), selection: Self.work).artOpacity == 1)
        #expect(WindowBackdrop(Self.tokens(blur: 20), selection: Self.work).artOpacity == 1)
        #expect(WindowBackdrop(Self.tokens(blur: 0), selection: Self.work).artOpacity == 1)
        #expect(WindowBackdrop(Self.tokens(blur: -2)).artOpacity == 1)
        // Reduce Transparency makes the window opaque, art and all.
        #expect(WindowBackdrop(Self.tokens(blur: -2), reduceTransparency: true, selection: Self.work).artOpacity == 1)
    }

    /// Liquid Glass makes a small color near white very large: the default light theme leaned toward
    /// a blue desktop (`appearance.wallpaperTint`) showed as strong blue on macOS 27. A light tint
    /// goes to the glass as gray at its brightness; a dark tint keeps its color.
    @Test func lightTintsReachLiquidGlassAsGray() throws {
        func srgb(_ color: NSColor) throws -> [CGFloat] {
            let c = try #require(color.usingColorSpace(.sRGB))
            return [c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent]
        }
        func isGray(_ c: [CGFloat]) -> Bool { abs(c[0] - c[1]) < 0.001 && abs(c[1] - c[2]) < 0.001 }
        // The default light theme, alone and leaned toward the desktop.
        let theme = try srgb(WindowMaterialView.liquidGlassTint(NSColor(srgbRed: 254 / 255, green: 1, blue: 1, alpha: 0.8)))
        #expect(isGray(theme) && theme[0] > 0.999 && theme[3] == 0.8)
        let leaned = try srgb(WindowMaterialView.liquidGlassTint(NSColor(srgbRed: 0xD6 / 255, green: 0xC0 / 255, blue: 1, alpha: 1)))
        #expect(isGray(leaned) && leaned[0] > 0.999)
        // A dark theme's color reaches the glass unchanged.
        let dark = NSColor(srgbRed: 0.10, green: 0.12, blue: 0.20, alpha: 1)
        let kept = try srgb(WindowMaterialView.liquidGlassTint(dark))
        #expect(abs(kept[0] - 0.10) < 0.001 && abs(kept[1] - 0.12) < 0.001 && abs(kept[2] - 0.20) < 0.001)
        // Between the two ends, the color fades: some is left, less than before.
        let mid = try srgb(WindowMaterialView.liquidGlassTint(NSColor(colorSpace: .sRGB, hue: 0.6, saturation: 0.4, brightness: 0.625, alpha: 1)))
        let midSaturation = (mid.prefix(3).max()! - mid.prefix(3).min()!) / mid.prefix(3).max()!
        #expect(abs(midSaturation - 0.2) < 0.01)
    }
}
