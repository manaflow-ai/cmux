#if os(iOS)
@testable import CmuxMobileBrowserStream
import Testing
import UIKit

/// A page dialog's title, the page's origin, read "events.examp-le.test" on a German phone at a large text
/// size: the system alert hyphenated the host. The title is drawn with a word joiner between letters, so a
/// line can end inside it only after the address's own marks.
@Suite struct DialogTitleHyphenationTests {
    static let origin = "https://events.example.test"

    @Test func keepsTheTitleAndJoinsOnlyLetters() {
        let joined = StreamedDialogTitle.unhyphenated(Self.origin)
        #expect(joined.replacingOccurrences(of: "\u{2060}", with: "").replacingOccurrences(of: "\u{200B}", with: "") == Self.origin)
        #expect(joined.contains("e\u{2060}x\u{2060}a\u{2060}m\u{2060}p\u{2060}l\u{2060}e"))
        #expect(!joined.contains("\u{2060}."))
        #expect(joined.contains(".\u{200B}t\u{2060}e\u{2060}s\u{2060}t"))
        #expect(!joined.contains("/\u{2060}"))
        #expect(StreamedDialogTitle.unhyphenated("") == "")
    }

    /// The title laid out in German with hyphenation on, at the alert's title size for the largest standard
    /// text size, at every width from 160 to 420 pt (a word that fits a line): the plain origin ends a line inside a word at some
    /// width (the bug), the joined one at none.
    @Test func germanLayoutBreaksTheOriginOnlyAtItsOwnMarks() {
        let widths = stride(from: CGFloat(160), through: 420, by: 4)
        let plain = widths.flatMap { Self.lineEnds(Self.origin, width: $0) }
        #expect(plain.contains { !StreamedDialogTitle.breaks.contains($0) }, "the control lost its mid-word break: \(plain)")
        let joined = StreamedDialogTitle.unhyphenated(Self.origin)
        for width in widths {
            let ends = Self.lineEnds(joined, width: width)
            #expect(ends.allSatisfy { StreamedDialogTitle.breaks.contains($0) }, "a line ends inside a word at \(width) pt: \(ends)")
        }
    }

    /// The last visible character of each line but the last.
    static func lineEnds(_ title: String, width: CGFloat) -> [Character] {
        let style = NSMutableParagraphStyle()
        style.hyphenationFactor = 1
        let storage = NSTextStorage(string: title, attributes: [
            .font: UIFont.systemFont(ofSize: 34, weight: .semibold),
            .paragraphStyle: style,
            NSAttributedString.Key("NSLanguage"): "de",
        ])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let characters = Array(title.utf16)
        var ends: [Character] = []
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { _, _, _, glyphs, _ in
            let range = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            guard NSMaxRange(range) < characters.count else { return }
            var index = NSMaxRange(range) - 1
            while index > range.location, characters[index] == 0x20 || characters[index] == 0x2060 || characters[index] == 0x200B { index -= 1 }
            ends.append(Character(UnicodeScalar(characters[index])!))
        }
        return ends
    }
}
#endif
