import CmuxTheme
@testable import CmuxNextDesign
import Testing
import CmuxNextDesignTokens

/// Leo, 2026-12-11: "light mode the tinting on the background is a bit uncomfy and too intense. dark mode is
/// slightly alright pretty often. but things get too weird i guess because the lighter mode tint causes the
/// colouring to dominate the background to much." A light theme lays a denser veil over a picture and its
/// Settings cards lift off the art; a dark theme keeps what it had.
@Suite struct LightTintOverArtTests {
    static let claudeLight: ThemeTokens = {
        var input = ThemeInput.ghosttyDefault
        input.background = ThemeRGB(hex: 0xFAF9F5)
        input.foreground = ThemeRGB(hex: 0x141413)
        return ThemeTokens.derive(from: input)
    }()
    static let dark = ThemeTokens.derive(from: .ghosttyDefault)
    static let picture = BackdropSelection.art(.vanGoghStarryNight)

    @Test func aLightThemeVeilsThePictureMore() {
        #expect(!Self.claudeLight.isDark)
        #expect(abs(Self.claudeLight.wallpaperTintOpacity - 0.76) < 0.0001)
        #expect(WindowBackdrop(Self.claudeLight, selection: Self.picture).tintOpacity > 0.75)
    }

    @Test func aDarkThemeKeepsItsTint() {
        // The dark formula is the one before 2026-12-11: floor 0.62, headroom and luminance as they were.
        let tokens = Self.dark
        let headroom = min(max((tokens.textPrimary.contrast(with: tokens.windowBackground) - 4.5) / 8, 0), 1)
        let bias = min(max((tokens.windowBackground.relativeLuminance - 0.18) * 0.12, -0.03), 0.08)
        #expect(abs(tokens.wallpaperTintOpacity - min(max(0.62 + (1 - headroom) * 0.10 + bias, 0.52), 0.76)) < 0.0001)
    }

    /// Over a picture a light card lifts by the theme background; secondary text on it holds 4.5:1 and tertiary
    /// 3:1 over the darkest pixel the picture can have, for every kind of light theme, and none lifts less than 0.6.
    @Test(arguments: [
        (0xFAF9F5, 0x141413), // Claude Light
        (0xEFF1F5, 0x4C4F69), // Catppuccin Latte
        (0xFDF6E3, 0x657B83), // Solarized Light (low contrast)
        (0xFFFFFF, 0x1F2328), // GitHub Light Default
        (0xFFFFFF, 0x000000), // Apple System Colors Light
        (0xFBF1C7, 0x3C3836), // Gruvbox Light (warm)
        (0xE5E9F0, 0x414858), // Nord Light (cool)
        (0xFFFF00, 0x000000), // Hot Dog Stand (Mustard) (saturated)
    ])
    func aLightCardLiftsOffThePicture(background: UInt32, foreground: UInt32) {
        var input = ThemeInput.ghosttyDefault
        input.background = ThemeRGB(hex: background)
        input.foreground = ThemeRGB(hex: foreground)
        let tokens = ThemeTokens.derive(from: input)
        guard !tokens.isDark else { return }
        let backdrop = WindowBackdrop(tokens, selection: Self.picture)
        let lift = backdrop.cardLift(tokens)
        #expect(lift >= WindowBackdrop.lightCardLift && lift <= WindowBackdrop.lightCardLiftCeiling)
        let card = backdrop.cardFill(tokens)
        #expect(card == tokens.surfaceBackground.withAlpha(lift))
        let black = ThemeRGB(red: 0, green: 0, blue: 0, alpha: 1)
        let window = tokens.windowBackground.withAlpha(backdrop.tintOpacity).composited(over: black)
        let ground = card.composited(over: window)
        #expect(tokens.textSecondary.contrast(with: ground) >= 4.5, "\(String(background, radix: 16)) secondary")
        #expect(tokens.textTertiary.contrast(with: ground) >= 3.0, "\(String(background, radix: 16)) tertiary")
    }

    /// Pages get the same lift (`--cmux-picture-card-lift`): 0.6 over a picture in a light theme, else 0.
    @Test func pagesGetTheLift() {
        #expect(WindowBackdrop(Self.claudeLight, selection: Self.picture).cardLift(Self.claudeLight) >= WindowBackdrop.lightCardLift)
        #expect(WindowBackdrop(Self.claudeLight).cardLift(Self.claudeLight) == 0)
        #expect(WindowBackdrop(Self.dark, selection: Self.picture).cardLift(Self.dark) == 0)
    }

    @Test func otherCardsKeepTheirFilm() {
        #expect(WindowBackdrop(Self.claudeLight).cardFill(Self.claudeLight) == Self.claudeLight.cardFill)
        #expect(WindowBackdrop(Self.dark, selection: Self.picture).cardFill(Self.dark) == Self.dark.cardFill)
    }
}
