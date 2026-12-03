import Testing
@testable import CmuxDesignSystem

@Suite struct TokenTests {
    @Test func hexParsesToComponents() {
        let value = RGBA(hex: "#FF8000")
        #expect(value.red == 1)
        #expect(abs(value.green - 128.0 / 255) < 0.0001)
        #expect(value.blue == 0)
        #expect(value.alpha == 1)
    }

    @Test func invalidHexIsMidGray() {
        #expect(RGBA(hex: "nope") == RGBA(red: 0.5, green: 0.5, blue: 0.5))
    }

    @Test func tokenPicksAppearanceAndContrast() {
        let colors = ThemeColors()
        #expect(colors.label.value(isDark: true, highContrast: false) == RGBA(hex: "#FFFFFF"))
        #expect(colors.label.value(isDark: false, highContrast: false) == RGBA(hex: "#000000"))
        #expect(colors.label2.value(isDark: true, highContrast: true).alpha == 0.7)
        // No high-contrast value: falls back to the plain one.
        #expect(colors.success.value(isDark: false, highContrast: true) == RGBA(hex: "#34C759"))
    }

    @Test func accentIsNeutralByDefault() {
        let colors = ThemeColors()
        #expect(colors.accent == colors.label)
        #expect(colors.onAccent.dark == RGBA(hex: "#000000"))
    }

    @Test func teamColorResolvesStoredDarkHex() {
        #expect(TeamColor.token(forStoredHex: "#0a84ff").light == RGBA(hex: "#007AFF"))
        #expect(TeamColor.token(forStoredHex: "#123456").light == RGBA(hex: "#123456"))
        #expect(TeamColor.palette.count == 13)
    }

    @Test func sidebarWidthIsClamped() {
        let metrics = ThemeMetrics()
        #expect(metrics.sidebarWidth(forScreenWidth: 320) == 300)
        #expect(metrics.sidebarWidth(forScreenWidth: 430) == 323)
        #expect(metrics.sidebarWidth(forScreenWidth: 1000) == 360)
    }

    @Test func codeFieldKeepsLettersAndDigits() {
        #expect(CodeField.normalized("12a-b4 5678", length: 6) == "12AB45")
    }

    @Test func emojiDetection() {
        #expect(Avatar.isEmoji("🚀"))
        #expect(!Avatar.isEmoji("A"))
        #expect(!Avatar.isEmoji("7"))
    }
}
