#if os(iOS)
import UIKit

/// A long prompt opens folded on its first twenty lines, the last one faded, with Show more under
/// them in the bubble, as the Mac's does (webviews `conversation/promptCollapse.ts`
/// `COLLAPSED_PROMPT_LINES`, `ClampedText`, `ExpandRow`; Leo, 2026-11-07: twenty lines). Show less
/// folds it again. The choice is the transcript's (``key(rowID:)``), so a reused cell keeps it.
enum PromptFold {
    /// The lines a folded prompt shows.
    static let lines = 20
    /// The Show more row inside the bubble's bottom: its 4 pt above a 20 pt line (`.cv-user__more`).
    static let rowHeight: CGFloat = 24
    /// A folded prompt is cut from at most this much of its head: twenty lines of any width fit in
    /// far less, and a pasted log of megabytes is never laid out whole to draw twenty lines of it
    /// (the Mac's `HUGE_PROMPT_HEAD_CHARS`).
    static let headChars = 6_000

    static func key(rowID: String) -> String { "code-\(rowID)" }

    /// A count of lines that folds.
    static func isLong(_ lineCount: CGFloat) -> Bool { lineCount > CGFloat(lines) }

    static func label(open: Bool) -> String { open ? String(localized: "Show less", bundle: .module) : String(localized: "Show more", bundle: .module) }

    /// Where `text`, laid out `width` wide, starts its line after the first ``lines`` (a UTF-16
    /// offset into `text`), or nil when it fits in them.
    static func cut(_ text: NSAttributedString, width: CGFloat) -> Int? {
        let head = text.length > headChars ? text.attributedSubstring(from: NSRange(location: 0, length: headChars)) : text
        let storage = NSTextStorage(attributedString: head)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        var count = 0
        var start: Int?
        layout.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs)) { _, _, _, glyphs, stop in
            count += 1
            if count > lines {
                start = layout.characterIndexForGlyph(at: glyphs.location)
                stop.pointee = true
            }
        }
        if let start { return start }
        // A head cut from a longer prompt that laid out in twenty lines still hides the rest.
        return head.length < text.length ? head.length : nil
    }

    /// `text` folded at `cut`: the lines before it, its last line faded as the Mac's mask fades it.
    static func folded(_ text: NSAttributedString, at cut: Int, width: CGFloat) -> NSAttributedString {
        var end = cut
        let string = text.string as NSString
        // The line break that ends the last shown line is not drawn.
        while end > 0, CharacterSet.newlines.contains(UnicodeScalar(string.character(at: end - 1)) ?? " ") { end -= 1 }
        let shown = NSMutableAttributedString(attributedString: text.attributedSubstring(from: NSRange(location: 0, length: end)))
        // The last shown line: from the start of the line fragment that holds `end - 1`.
        let storage = NSTextStorage(attributedString: shown)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        guard end > 0 else { return shown }
        let glyph = layout.glyphIndexForCharacter(at: end - 1)
        var lineGlyphs = NSRange()
        _ = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &lineGlyphs)
        let lineChars = layout.characterRange(forGlyphRange: lineGlyphs, actualGlyphRange: nil)
        shown.enumerateAttribute(.foregroundColor, in: lineChars) { value, range, _ in
            let color = (value as? UIColor) ?? .label
            shown.addAttribute(.foregroundColor, value: color.withAlphaComponent(0.35), range: range)
        }
        return shown
    }

    /// A rough count of the lines `text` takes in a column `chars` characters wide: the SwiftUI
    /// bubble's guess whether it needs the row (it draws only at accessibility sizes and with
    /// attachments; the native bubble measures).
    static func roughLines(_ text: String, chars: Int) -> Int {
        let perRow = max(8, chars)
        var total = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            total += max(1, (line.count + perRow - 1) / perRow)
            if total > lines { return total }
        }
        return total
    }
}
#endif
