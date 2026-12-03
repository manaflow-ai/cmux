import SwiftUI

/// Type roles. SF Pro through Dynamic Type text styles only, so every role scales with the
/// person's text size; the two monospaced roles scale with the style they sit beside.
///
/// A feature picks a role, never a size. A fixed `.system(size:)` belongs only where the glyph is
/// sized to its container (an avatar's initial, a symbol in a fixed circle).
public enum Typeface {
    /// Centered toolbar titles. 17 semibold.
    public static let screenTitle = Font.headline
    /// A drawer's leading title. 22 semibold.
    public static let sidebarTitle = Font.title2.weight(.semibold)
    /// A setup page's headline. 28 bold.
    public static let heroTitle = Font.title.weight(.bold)
    /// The welcome headline. 28 semibold, never a serif.
    public static let welcomeTitle = Font.title.weight(.semibold)
    /// The "cmux" wordmark beside the mark. 22 semibold.
    public static let wordmark = Font.title2.weight(.semibold)
    /// A sheet's leading title. 20 semibold.
    public static let sheetTitle = Font.title3.weight(.semibold)
    /// Empty and failure titles. 17 semibold.
    public static let emptyTitle = Font.headline
    /// Prose and message text. 17 regular.
    public static let body = Font.body
    /// A row's first line. 17 regular.
    public static let rowTitle = Font.body
    /// A row's first line when the row is unread or needs the person. 17 semibold.
    public static let rowTitleStrong = Font.body.weight(.semibold)
    /// A row's second line. 15 regular.
    public static let rowSubtitle = Font.subheadline
    /// Timestamps, durations, footers. 13 regular.
    public static let meta = Font.footnote
    /// A section header in a plain list. 13 semibold.
    public static let sectionHeader = Font.footnote.weight(.semibold)
    /// Chips and pills. 15 medium.
    public static let chip = Font.subheadline.weight(.medium)
    /// Capsule button labels. 17 semibold.
    public static let cta = Font.headline
    /// A tool call's line in a transcript. 15 regular.
    public static let toolRow = Font.subheadline
    /// Code. 13 monospaced.
    public static let code = Font.system(.footnote, design: .monospaced)
    /// A code card's file name or language. 13 medium.
    public static let codeLabel = Font.footnote.weight(.medium)
    /// A diff's line numbers. 11 monospaced.
    public static let diffGutter = Font.system(.caption2, design: .monospaced)
    /// One digit of a pairing or sign-in code. 22 monospaced medium.
    public static let codeDigit = Font.system(.title2, design: .monospaced).weight(.medium)
    /// The legal line. 11 regular.
    public static let legal = Font.caption2

    /// Extra line spacing for prose set in `body` (a 28 pt pitch at the default size).
    public static let bodyLineSpacing: CGFloat = 6

    /// Every role with its name and what it is for, for the catalog.
    public static let all: [(name: String, font: Font, use: String)] = [
        ("screenTitle", screenTitle, "Toolbar titles"),
        ("sidebarTitle", sidebarTitle, "Drawer titles"),
        ("heroTitle", heroTitle, "Setup headlines"),
        ("welcomeTitle", welcomeTitle, "Welcome headline"),
        ("wordmark", wordmark, "cmux wordmark"),
        ("sheetTitle", sheetTitle, "Sheet titles"),
        ("emptyTitle", emptyTitle, "Empty and failure titles"),
        ("body", body, "Prose, messages"),
        ("rowTitle", rowTitle, "Row first line"),
        ("rowTitleStrong", rowTitleStrong, "Unread row first line"),
        ("rowSubtitle", rowSubtitle, "Row second line"),
        ("meta", meta, "Timestamps, footers"),
        ("sectionHeader", sectionHeader, "Plain list headers"),
        ("chip", chip, "Chips and pills"),
        ("cta", cta, "Capsule buttons"),
        ("toolRow", toolRow, "Tool call lines"),
        ("code", code, "Code"),
        ("codeLabel", codeLabel, "Code card labels"),
        ("diffGutter", diffGutter, "Diff line numbers"),
        ("codeDigit", codeDigit, "Code entry digits"),
        ("legal", legal, "Legal line"),
    ]
}
