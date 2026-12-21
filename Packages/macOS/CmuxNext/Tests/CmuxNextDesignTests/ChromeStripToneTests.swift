import CmuxTheme
@testable import CmuxNextDesign
import CmuxNextDesignTokens
import Testing

/// Classic's chrome tone (``ChromeStripTone``, design-propose dp-b00427d1e5): the sidebar and the tab bar one quiet
/// OKLCH step darker than the content in light and dark themes, the theme's text still readable on it, and the user's
/// own surface color or two-tone winning over it.
struct ChromeStripToneTests {
    static let themes: [(name: String, background: UInt32, foreground: UInt32)] = [
        ("classic dark", 0x272823, 0xF8F8F2),
        ("dark", 0x1E1E1E, 0xD4D4D4),
        ("black", 0x000000, 0xFFFFFF),
        ("light", 0xFFFFFF, 0x24292F),
        ("solarized light", 0xFDF6E3, 0x657B83),
    ]

    static func tokens(_ background: UInt32, _ foreground: UInt32) -> ThemeTokens {
        ThemeTokens.derive(from: ThemeInput(background: ThemeRGB(hex: background), foreground: ThemeRGB(hex: foreground)))
    }

    @Test(arguments: themes.map(\.name))
    func theToneIsAQuietDarkerStepThatKeepsTextReadable(name: String) throws {
        let theme = try #require(Self.themes.first { $0.name == name })
        let tokens = Self.tokens(theme.background, theme.foreground)
        let ground = tokens.surfaceBackground.withAlpha(1)
        let tone = ChromeStripTone.color(tokens: tokens)
        let step = ground.oklch.lightness - tone.oklch.lightness
        if ground.oklch.lightness > ChromeStripTone.darkStep {
            #expect(step > 0.01, "\(name): the tone is not darker than the content (step \(step))")
        }
        #expect(step < 0.08, "\(name): the tone is a loud step (\(step)), not a quiet one")
        #expect(tone.contrast(with: tokens.textPrimary.withAlpha(1)) >= TwoTone.textMinimum - 0.01,
                "\(name): primary text is unreadable on the tone")
    }

    @Test func onlyTheSidebarAndTabBarTakeTheTone() {
        let tokens = Self.tokens(0x272823, 0xF8F8F2)
        let backgrounds = SurfaceBackgrounds(stripTone: true)
        let tone = ChromeStripTone.color(tokens: tokens)
        #expect(backgrounds.effective(.sidebar, tokens: tokens)?.color == tone)
        #expect(backgrounds.effective(.tabBar, tokens: tokens)?.color == tone)
        for kind in [SurfaceKind.terminal, .agentPane, .newTabPage, .home] {
            #expect(backgrounds.effective(kind, tokens: tokens) == nil, "\(kind) takes the chrome tone")
        }
        #expect(SurfaceBackgrounds().effective(.sidebar, tokens: tokens) == nil, "the tone paints without Classic")
    }

    @Test func theUsersColorAndTwoToneWinOverTheTone() {
        let tokens = Self.tokens(0x272823, 0xF8F8F2)
        let red = ThemeRGB(hex: 0xFF0000)
        let own = SurfaceBackgrounds(overrides: [.sidebar: SurfaceBackground(color: red)], stripTone: true)
        #expect(own.effective(.sidebar, tokens: tokens)?.color == red)
        let twoTone = SurfaceBackgrounds(twoTone: .charcoalRose, stripTone: true)
        #expect(twoTone.effective(.tabBar, tokens: tokens)?.color == TwoTone.charcoalRose.color(for: .tabBar, tokens: tokens))
        // An opacity alone keeps the tone's color and the user's opacity.
        let faded = SurfaceBackgrounds(overrides: [.tabBar: SurfaceBackground(opacity: 0.5)], stripTone: true)
        #expect(faded.effective(.tabBar, tokens: tokens) == SurfaceBackground(color: ChromeStripTone.color(tokens: tokens), opacity: 0.5))
    }
}
