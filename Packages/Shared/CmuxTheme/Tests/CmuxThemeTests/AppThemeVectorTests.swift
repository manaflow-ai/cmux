import CmuxTheme
import Foundation
import Testing

/// `AppTheme` is a line-for-line port of the web module (`webviews/src/theme/appTheme.ts`), and
/// `schemas/theme/app-theme-vectors.json` holds that module's output (its exporter, checked fresh by
/// `webviews/test/app-theme.test.ts`). Replaying every case keeps the two from drifting: the native
/// chrome and the Settings swatches draw the same accent (issue 66144: a person picked Cyan and the
/// chrome of a space themed Vesper drew its pink ANSI cyan slot).
@Suite struct AppThemeVectorTests {
    private struct Vectors: Decodable {
        let cases: [Case]
    }

    private struct Case: Decodable {
        struct Input: Decodable {
            let background: String
            let foreground: String
            let palette: [String?]
            let accentColor: String?
        }

        let name: String
        let input: Input
        let accent: String?
        let isDark: Bool
        let tokens: [String: String]
    }

    private static func vectors() throws -> Vectors {
        // Packages/Shared/CmuxTheme/Tests/CmuxThemeTests/<file> -> the repository root, six levels up.
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let data = try Data(contentsOf: root.appendingPathComponent("schemas/theme/app-theme-vectors.json"))
        return try JSONDecoder().decode(Vectors.self, from: data)
    }

    private static func color(_ hex: String) throws -> ThemeRGB {
        try #require(ThemeRGB(cssHex: hex), "not a color: \(hex)")
    }

    @Test func everyVectorDerivesTheWebModulesTokens() throws {
        let cases = try Self.vectors().cases
        #expect(cases.count > 50)
        // The named-accent cases must stay in the file (export-app-theme-vectors.ts NAMED).
        #expect(cases.contains { $0.name == "Vesper" && $0.accent == "cyan" })
        for item in cases {
            let accent = try #require(ThemeAccent(rawValue: item.accent ?? "neutral"), "\(item.name): accent \(item.accent ?? "")")
            let theme = AppTheme.derive(
                background: try Self.color(item.input.background),
                foreground: try Self.color(item.input.foreground),
                palette: try item.input.palette.map { try $0.map(Self.color) },
                accent: accent,
                accentColor: try item.input.accentColor.map(Self.color)
            )
            #expect(theme.isDark == item.isDark, "\(item.name) \(accent): isDark")
            for token in AppTheme.Token.allCases {
                #expect(AppTheme.hex(theme[token]) == item.tokens[token.rawValue], "\(item.name) \(accent): \(token)")
            }
        }
    }

    /// Cyan on Vesper: its ANSI cyan slot is pink (#ea83a5, bright #f591b2), so the accent takes the
    /// palette's cyan-reading color instead (its bright green, a mint), never the pink slot.
    @Test func cyanOnVesperIsCyanNotItsPinkSlot() throws {
        let vesper = try #require(try Self.vectors().cases.first { $0.name == "Vesper" && $0.accent == "cyan" })
        let palette = try vesper.input.palette.map { try $0.map(Self.color) }
        #expect(palette[6] == ThemeRGB(hex: 0xEA83A5))
        let theme = AppTheme.derive(background: try Self.color(vesper.input.background),
                                    foreground: try Self.color(vesper.input.foreground),
                                    palette: palette, accent: .cyan)
        #expect(AppTheme.hex(theme[.accent]) == "#99ffe4")
        #expect(AppTheme.hex(theme[.focusRing]) == "#99ffe4")
    }
}
