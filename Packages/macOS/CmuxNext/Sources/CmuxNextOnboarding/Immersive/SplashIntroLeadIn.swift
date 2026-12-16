import AppKit
import CoreText

/// The Splash intro's first part, which the opening terminal plays itself while the Splash page loads and
/// the launch runs: the prompt fades in, the cursor blinks twice, `cmux welcome` types out, Return prints
/// the welcome banner, and a new prompt waits. The times, the text and the colours are the page's own
/// (`SplashBezelBounceStage.tsx`: `TYPE_START_AT`, `TYPE_KEY_OFFSETS_MS`, `RETURN_AT`, `PRINT_START_AT`,
/// `CMD_TEXT`, `WELCOME_*`); the page joins this timeline and takes the terminal's place while the
/// banner stands still, before the text breaks apart.
enum SplashIntroLeadIn {
    static let prompt = "~ % "
    static let command = "cmux welcome"
    /// The prompt's and the cursor's fade from the timeline's zero.
    static let promptFadeMs: Double = 45
    /// The cursor before the typing: lit from 0, dark from 220, lit from 420, dark from 620.
    static let cursorFlipsMs: [Double] = [220, 420, 620]
    static let typeStartMs: Double = 760
    static let typeKeyOffsetsMs: [Double] = [0, 95, 185, 290, 410, 585, 675, 760, 850, 935, 1025, 1110]
    static let returnAtMs: Double = 1950
    /// The banner's lines print from here, each `printRowStaggerMs` after the last, over `printRowFadeMs`.
    static let printStartMs: Double = 2040
    static let printRowStaggerMs: Double = 13
    static let printRowFadeMs: Double = 34
    /// The prompt under the banner: it fades in from here, and its cursor turns every `postCursorTurnMs`.
    static let postPromptAtMs: Double = printStartMs + 240
    static let postPromptFadeMs: Double = 70
    static let postCursorTurnMs: Double = 420
    /// The text breaks apart here. Only the page plays it.
    static let breakStartMs: Double = printStartMs + 900
    /// A page that joined holds its timeline here, on the printed banner, until the app has the page on
    /// screen in the terminal's place (`JOIN_HOLD_AT` in the page).
    static let pageHoldAtMs: Double = breakStartMs - 30
    /// From the frame that shows the page to the time its timeline goes on: the trip of that word to the page.
    static let pageResumeLeadMs: Double = 80
    /// When the page asks to take the terminal's place: late in the banner's still time, so the opening
    /// terminal (which a busy main thread cannot hold) covers as much of the launch as it can, and a
    /// takeover with no wait still lets the text break apart on time.
    static let pageShowAtMs: Double = pageHoldAtMs - pageResumeLeadMs

    /// The time of each key of ``command``, in ms from the timeline's zero.
    static var keyTimesMs: [Double] { typeKeyOffsetsMs.map { typeStartMs + $0 } }

    /// The sounds of this part, on the timeline's clock.
    static var cues: [OnboardingSoundEngine.SplashCue] {
        [OnboardingSoundEngine.SplashCue(cue: .angelicWake, atMs: 0)]
            + keyTimesMs.map { OnboardingSoundEngine.SplashCue(cue: .splashKeystroke, atMs: $0) }
            + [OnboardingSoundEngine.SplashCue(cue: .splashReturn, atMs: returnAtMs)]
    }

    typealias RGB = (red: CGFloat, green: CGFloat, blue: CGFloat)
    static let promptRGB: RGB = (176, 180, 188)
    static let commandRGB: RGB = (224, 226, 232)

    /// One character in one cell of the terminal's grid.
    struct Glyph {
        let column: Int
        let character: Character
        let rgb: RGB
        let bold: Bool
    }

    /// One line of the banner: its place in the print order and its line, in line heights below the banner's top.
    struct BannerRow {
        let printRow: Int
        let line: CGFloat
        var glyphs: [Glyph]
    }

    static func glyphs(_ text: String, from column: Int, rgb: RGB, bold: Bool = false) -> [Glyph] {
        text.enumerated().compactMap { offset, character in
            character == " " ? nil : Glyph(column: column + offset, character: character, rgb: rgb, bold: bold)
        }
    }

    private static let chevron: [(text: String, rgb: RGB)] = [
        ("  ::", (0, 212, 255)),
        ("    ::::", (24, 181, 250)),
        ("      ::::::", (48, 150, 245)),
        ("        ::::::", (72, 119, 241)),
        ("      ::::::", (96, 88, 239)),
        ("    ::::", (110, 73, 238)),
        ("  ::", (124, 58, 237)),
    ]
    private static let wordmark: [(character: Character, rgb: RGB)] = [
        ("c", (0, 212, 255)), ("m", (24, 181, 250)), ("u", (48, 150, 245)), ("x", (124, 58, 237)),
    ]
    private static let subtitles: [(row: Int, text: String)] = [
        (3, "the open source terminal"), (4, "built for coding agents"),
    ]
    private static let wordmarkColumn = 21
    static let shortcutsHeadLine: CGFloat = 8.3
    static let shortcuts: [(key: String, label: String)] = [
        ("⌘N", "New Workspace"), ("⌘T", "New Surface"), ("⌘P", "Go to Workspace..."),
        ("⌘B", "Toggle Left Sidebar"), ("⌥⌘B", "Toggle Right Sidebar"), ("⌘D", "Split Right"),
        ("⇧⌘D", "Split Down"), ("⇧⌘P", "Command Palette..."),
    ]

    /// The banner's lines, with the first `shortcutCount` shortcuts.
    static func bannerRows(shortcutCount: Int) -> [BannerRow] {
        var rows = chevron.enumerated().map { index, row in
            BannerRow(printRow: index, line: CGFloat(index), glyphs: glyphs(row.text, from: 0, rgb: row.rgb, bold: true))
        }
        rows[1].glyphs += wordmark.enumerated().map {
            Glyph(column: wordmarkColumn + $0.offset, character: $0.element.character, rgb: $0.element.rgb, bold: true)
        }
        for subtitle in subtitles {
            rows[subtitle.row].glyphs += glyphs(subtitle.text, from: wordmarkColumn, rgb: (130, 130, 140))
        }
        rows.append(BannerRow(printRow: 8, line: shortcutsHeadLine,
                              glyphs: glyphs("  Default shortcuts", from: 0, rgb: (212, 215, 222), bold: true)))
        for (index, shortcut) in shortcuts.prefix(shortcutCount).enumerated() {
            rows.append(BannerRow(printRow: 9 + index, line: shortcutsHeadLine + CGFloat(index) + 1.9,
                                  glyphs: glyphs("  " + shortcut.key, from: 0, rgb: promptRGB)
                                      + glyphs(shortcut.label, from: wordmarkColumn, rgb: (118, 122, 132))))
        }
        return rows
    }
}

extension NSFont {
    /// This font at the weight a page gives it with `font-weight`: the number is the system font's own
    /// weight axis value. AppKit's named weights are other values (semibold is lighter than a page's 600,
    /// medium is heavier than its 500), which shows as thinner or thicker stems beside the page's text.
    func withPageWeight(_ weight: CGFloat) -> NSFont {
        let weightAxis = NSNumber(value: 0x7767_6874) // 'wght'
        let descriptor = CTFontDescriptorCreateCopyWithVariation(CTFontCopyFontDescriptor(self as CTFont), weightAxis, weight)
        return CTFontCreateWithFontDescriptor(descriptor, pointSize, nil) as NSFont
    }
}

/// Where the page's canvas puts the terminal's text, in the terminal's top-down points (`fontSize`,
/// `charW`, `lineH`, `padLeft`, `promptY`, `bannerTopY`, `headY`, `postPromptY`, `curX`, `curW`, `curH`
/// in `SplashBezelBounceStage.tsx`).
struct SplashOpeningTextMetrics {
    let height: CGFloat
    let fontSize: CGFloat
    let font: NSFont
    let boldFont: NSFont
    let charW: CGFloat
    let lineH: CGFloat
    static let padLeft: CGFloat = 24
    /// The prompt line's middle: the 42 pt bar and 20 pt below it.
    static let promptY: CGFloat = 42 + 20

    init(terminalHeight height: CGFloat) {
        self.height = height
        fontSize = round(max(10.5, min(13.5, height / 32.0)) * 2.0) / 2.0
        font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        boldFont = font.withPageWeight(600)
        let measured = ("M" as NSString).size(withAttributes: [.font: font]).width
        charW = measured > 4 ? measured : fontSize * 0.602
        lineH = round(fontSize * 1.38)
    }

    var bannerTopY: CGFloat { Self.promptY + round(lineH * 1.65) }
    var headY: CGFloat { bannerTopY + SplashIntroLeadIn.shortcutsHeadLine * lineH }
    /// How many shortcuts fit under the heading.
    var shortcutCount: Int {
        let room = Int(floor((height - (headY + 1.8 * lineH) - 24) / lineH))
        return min(SplashIntroLeadIn.shortcuts.count, max(5, room))
    }
    var postPromptY: CGFloat { headY + (CGFloat(shortcutCount) + 2.35) * lineH }
    var hasPostPromptRoom: Bool { postPromptY <= height - 14 }

    /// From a line's middle down to its baseline, as the canvas places `textBaseline = "middle"`: half the
    /// font's whole-point height, less its whole-point descent.
    var middleToBaseline: CGFloat {
        let ascent = Int(font.ascender.rounded()), descent = Int((-font.descender).rounded())
        return CGFloat((ascent + descent) / 2 - descent)
    }

    /// A whole-point frame around the cells `columns` of the line with its middle at `lineY`, with room
    /// for each glyph's edge pixels.
    func cellsFrame(_ columns: ClosedRange<Int>, lineY: CGFloat) -> CGRect {
        let minX = floor(Self.padLeft + CGFloat(columns.lowerBound) * charW) - 3
        let maxX = ceil(Self.padLeft + CGFloat(columns.upperBound + 1) * charW) + 3
        let minY = floor(lineY - lineH * 0.5) - 3
        return CGRect(x: minX, y: minY, width: maxX - minX, height: lineH + 7)
    }

    /// The block cursor in the cell `column` of the line with its middle at `lineY`.
    func cursorFrame(column: Int, lineY: CGFloat) -> CGRect {
        let curH = round(fontSize * 1.18)
        return CGRect(x: cursorX(column: column), y: floor(lineY - curH * 0.5 + 0.5), width: round(charW), height: curH)
    }

    func cursorX(column: Int) -> CGFloat {
        floor(Self.padLeft + CGFloat(column) * charW + 0.5)
    }
}
