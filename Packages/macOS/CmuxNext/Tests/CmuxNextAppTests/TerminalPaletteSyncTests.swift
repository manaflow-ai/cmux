@testable import CmuxNextApp
import CmuxNextDaemon
@testable import CmuxNextTerminal
import Testing

/// The active Ghostty palette is converted into the sparse decimal map accepted by
/// `set-default-colors`, so theme changes update OSC 4 answers as well as OSC 10/11/12.
struct TerminalPaletteSyncTests {
    @Test func activeThemePaletteBecomesDecimalHexEntries() {
        let theme = GhosttyThemeColors(
            background: .init(r: 0x20, g: 0x20, b: 0x20),
            foreground: .init(r: 0xf2, g: 0xec, b: 0xbc),
            palette: [
                .init(r: 0xc8, g: 0x40, b: 0x53),
                .init(r: 0x12, g: 0x34, b: 0x56),
            ],
            selectionBackground: nil,
            selectionForeground: nil,
            cursor: nil,
            backgroundOpacity: 1,
            backgroundBlur: 0
        )

        let defaults = TerminalDefaultColors(theme)

        #expect(defaults.palette == ["0": "#c84053", "1": "#123456"])
        #expect(defaults.foreground == "#f2ecbc")
        #expect(defaults.background == "#202020")
    }
}
