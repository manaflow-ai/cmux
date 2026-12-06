import Foundation
@testable import CmuxNextTerminal
import Testing

/// Cmd+F draws its matches in Ghostty's search colors: `search-background` and `search-foreground` on
/// every match, `search-selected-background` and `search-selected-foreground` on the selected one. Ghostty
/// puts them in place of the cell's own colors, opaque, so a program's backgrounds, inverse or bold text
/// do not change how a match looks; dim text keeps `faint-opacity` (Lawrence 2026-12-03: "match ghostty
/// colors for cmd f, in all cases"). These hold the colors cmux resolves through libghostty's config: the
/// same as Ghostty's under every bundled theme and with cmux's own theme lines (the highlight color is the
/// selection's only), the user's own Ghostty keys when set, and a match readable on every theme.
@MainActor @Suite struct TerminalFindSearchColorsTests {
    /// The repository's bundled Ghostty themes (the app ships the same folder).
    static let themes = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Resources/ghostty/themes")

    /// Ghostty's defaults (`Config.zig`): black on golden yellow, black on soft peach for the selected match.
    static let ghosttyDefaults = SearchColors(background: "#ffe082", foreground: "#000000",
                                              selectedBackground: "#f2a57e", selectedForeground: "#000000")

    struct SearchColors: Equatable {
        var background: String
        var foreground: String
        var selectedBackground: String
        var selectedForeground: String
    }

    /// The search colors and faint opacity a config made of `text` resolves to.
    static func resolved(_ text: String) -> (colors: SearchColors?, faint: Double?) {
        let lines = GhosttyRuntime.phoneTerminalThemeLines(configText: text)
        func value(_ key: String) -> String? {
            lines.first { $0.hasPrefix("\(key) = ") }.map { String($0.dropFirst(key.count + 3)) }
        }
        let colors = value("search-background").flatMap { background in
            value("search-foreground").flatMap { foreground in
                value("search-selected-background").flatMap { selectedBackground in
                    value("search-selected-foreground").map {
                        SearchColors(background: background, foreground: foreground, selectedBackground: selectedBackground,
                                     selectedForeground: $0)
                    }
                }
            }
        }
        return (colors, value("faint-opacity").flatMap(Double.init))
    }

    static func rgb(_ hex: String) -> (Double, Double, Double) {
        let value = Int(hex.dropFirst(), radix: 16) ?? 0
        return (Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255, Double(value & 0xFF) / 255)
    }

    /// WCAG 2 contrast ratio of `a` on `b`.
    static func contrast(_ a: (Double, Double, Double), _ b: (Double, Double, Double)) -> Double {
        func channel(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        func luminance(_ c: (Double, Double, Double)) -> Double {
            0.2126 * channel(c.0) + 0.7152 * channel(c.1) + 0.0722 * channel(c.2)
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// Text at `alpha` over `background`, as the renderer blends faint text.
    static func blend(_ text: (Double, Double, Double), over background: (Double, Double, Double), alpha: Double)
        -> (Double, Double, Double) {
        (text.0 * alpha + background.0 * (1 - alpha), text.1 * alpha + background.1 * (1 - alpha),
         text.2 * alpha + background.2 * (1 - alpha))
    }

    @Test func everyBundledThemeKeepsGhosttysSearchColorsAndAMatchStaysReadable() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: Self.themes.path).filter { !$0.hasPrefix(".") }.sorted()
        #expect(names.count > 400, "the bundled themes were not found at \(Self.themes.path)")
        var unreadable: [String] = []
        for name in names {
            // The theme as cmux loads it after the user's files (its lines, its edits), with cmux's
            // highlight color (`appearance.highlightColor`) set.
            let text = Self.cmuxLines(theme: name, highlight: "#ff00aa").joined(separator: "\n")
            let (colors, faint) = Self.resolved(text)
            #expect(colors == Self.ghosttyDefaults, "\(name): Cmd+F colors are not Ghostty's")
            guard let colors else { continue }
            let faintAlpha = faint ?? 0.5
            for (text, background) in [(colors.foreground, colors.background), (colors.selectedForeground, colors.selectedBackground)] {
                let (fg, bg) = (Self.rgb(text), Self.rgb(background))
                // A match must read: WCAG AAA for normal text, and at least the large-text AA floor for dim text.
                if Self.contrast(fg, bg) < 7 || Self.contrast(Self.blend(fg, over: bg, alpha: faintAlpha), bg) < 3 {
                    unreadable.append("\(name) \(text) on \(background)")
                }
            }
            #expect(colors.background != colors.selectedBackground, "\(name): the selected match looks like the others")
        }
        #expect(unreadable.isEmpty, "matches under the contrast floor: \(unreadable.prefix(10))")
    }

    /// The lines cmux loads after the user's Ghostty files (`GhosttyRuntime.loadConfig`): the theme
    /// override with its edits, then the highlight color.
    static func cmuxLines(theme: String, highlight: String?) -> [String] {
        GhosttyRuntime.themeLines(themes.appending(path: theme).path, isDark: true, edits: GhosttyRuntime.themeEdits)
            + GhosttyRuntime.highlightLines(highlight)
    }

    @Test func theUsersOwnGhosttySearchKeysWin() {
        // The user's Ghostty config first, then cmux's theme lines, the order the app loads them in.
        let text = ([
            "search-background = #203040",
            "search-foreground = #f0f0f0",
            "search-selected-background = #f0c000",
            "search-selected-foreground = #101010",
        ] + Self.cmuxLines(theme: "Apple System Colors", highlight: "#ff00aa")).joined(separator: "\n")
        #expect(Self.resolved(text).colors == SearchColors(background: "#203040", foreground: "#f0f0f0",
                                                           selectedBackground: "#f0c000", selectedForeground: "#101010"))
    }
}
