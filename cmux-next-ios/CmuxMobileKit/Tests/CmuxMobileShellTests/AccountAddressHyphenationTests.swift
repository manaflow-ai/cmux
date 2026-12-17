#if os(iOS)
@testable import CmuxMobileDesign
import Testing
import UIKit

/// Connect your Mac's step 1 names the account address the person must type on their Mac. In German,
/// hyphenation split it as "…@manaf-low.dev", a hyphen the address does not have. The address is
/// drawn with a word joiner between letters, so a line can end inside it only after its own "@", "."
/// or "-".
@Suite struct AccountAddressHyphenationTests {
    static let address = "cmux-cloud-capture-journey@manaflow.dev"
    static let breaks: Set<Character> = ["@", ".", "-", " "]

    @Test func keepsTheAddressAndJoinsOnlyLetters() {
        let joined = ConnectMacSteps.unhyphenated(Self.address)
        #expect(joined.replacingOccurrences(of: "\u{2060}", with: "") == Self.address)
        #expect(joined.contains("m\u{2060}a\u{2060}n\u{2060}a\u{2060}f\u{2060}l\u{2060}o\u{2060}w"))
        for mark in ["@", ".", "-"] {
            #expect(!joined.contains("\u{2060}\(mark)"))
            #expect(!joined.contains("\(mark)\u{2060}"))
        }
    }

    /// The German sentence, laid out with hyphenation on at every step width from 200 to 380 pt: the plain
    /// address ends a line inside a word at some width (the bug, as "…@manaf-low.dev" on the phone), the
    /// joined one at none.
    @Test func germanLayoutBreaksTheAddressOnlyAtItsOwnMarks() {
        let widths = stride(from: CGFloat(200), through: 380, by: 4)
        let plain = widths.flatMap { Self.lineEnds(Self.address, width: $0) }
        #expect(plain.contains { !Self.breaks.contains($0) }, "the control lost its mid-word break: \(plain)")
        let joined = ConnectMacSteps.unhyphenated(Self.address)
        for width in widths {
            let ends = Self.lineEnds(joined, width: width)
            #expect(ends.allSatisfy { Self.breaks.contains($0) }, "a line ends inside the address at \(width) pt: \(ends)")
        }
    }

    /// The last visible character of each line but the last.
    static func lineEnds(_ address: String, width: CGFloat) -> [Character] {
        let style = NSMutableParagraphStyle()
        style.hyphenationFactor = 1
        let text = "Melde dich in cmux auf deinem Mac als \(address) an."
        let storage = NSTextStorage(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: 17, weight: .semibold),
            .paragraphStyle: style,
            NSAttributedString.Key("NSLanguage"): "de",
        ])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let characters = Array(text.utf16)
        var ends: [Character] = []
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { _, _, _, glyphs, _ in
            let range = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            guard NSMaxRange(range) < characters.count else { return }
            var index = NSMaxRange(range) - 1
            while index > range.location, characters[index] == 0x20 || characters[index] == 0x2060 { index -= 1 }
            ends.append(Character(UnicodeScalar(characters[index])!))
        }
        return ends
    }
}
#endif
