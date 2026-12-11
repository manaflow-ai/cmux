#if os(iOS)
import UIKit

/// A text run too tall for one label, cut into several labels at line ends.
///
/// A `UILabel` draws all of its text into one backing store the size of its frame. Past a size
/// the system gives it none, and the label shows nothing: an answer that was one paragraph of
/// about 4,000 words (21,000 pt at body size on an iPhone) drew blank, with its text all there
/// for VoiceOver, while 3,000 words (15,800 pt) still drew (fleet pair, 2026-12-11). The size
/// that fails depends on the screen's scale and the row's width, so no label is given a frame
/// taller than `limit`, which stays under the 16,384 px a GPU texture holds at 3x.
///
/// A run at or under `limit` is left exactly as it was laid out. A taller one becomes pieces of
/// whole lines, each in a frame that hugs it, stacked where the one label would have drawn those
/// lines: the row's height, its other frames and the run's total frame do not change.
enum ChatTallText {
    /// The tallest frame one label is given, in points.
    static let limit: CGFloat = 4096
    /// About how tall each piece of a cut run is.
    static let stride: CGFloat = 3072

    /// `layout` with every text run taller than `limit` cut into pieces (a row's text, a code
    /// card's code).
    static func cut(_ layout: ChatNativeLayout) -> ChatNativeLayout {
        var layout = layout
        switch layout.content {
        case .drawn(var drawn):
            guard drawn.texts.contains(where: { $0.frame.height > limit }) else { return layout }
            drawn.texts = drawn.texts.flatMap(cut)
            layout.content = .drawn(drawn)
        case .code(var code):
            guard code.bodySize.height > limit else { return layout }
            // Where `ChatCodeCardView` puts the code in its scroll area.
            let whole = ChatNativeLayout.Text(text: code.body, frame: CGRect(x: 16, y: 4, width: code.bodySize.width, height: code.bodySize.height))
            let pieces = cut(whole)
            guard pieces.count > 1 else { return layout }
            code.bodyPieces = pieces
            layout.content = .code(code)
        case .table:
            break
        }
        return layout
    }

    /// `run` as it is when its frame is at most `limit` tall, else its lines in pieces. The first
    /// piece carries the whole run's text for assistive technologies (`spoken`); the others are
    /// marked as continuing it.
    static func cut(_ run: ChatNativeLayout.Text) -> [ChatNativeLayout.Text] {
        guard run.frame.height > limit, run.text.length > 1 else { return [run] }
        let width = run.frame.width
        let ranges = lineGroups(run.text, width: width, pieces: Int((run.frame.height / stride).rounded(.up)))
        guard ranges.count > 1 else { return [run] }
        let parts: [(text: NSAttributedString, height: CGFloat)] = ranges.map { range in
            let text = piece(of: run.text, range)
            return (text, ChatNativeLayout.measureDrawn(text, width: width).height)
        }
        // The one label draws its lines with no font leading, centered in its frame: the pieces
        // start where that text would, and the space between two pieces is what the label puts
        // between the two lines there (the paragraph's line spacing).
        let drawn = min(ChatNativeLayout.measureDrawn(run.text, width: width).height, run.frame.height)
        let used = parts.reduce(0) { $0 + $1.height }
        let gap = max(0, (drawn - used) / CGFloat(parts.count - 1))
        var y = run.frame.minY + (run.frame.height - drawn) / 2
        var pieces: [ChatNativeLayout.Text] = []
        for (index, part) in parts.enumerated() {
            // On the pixel grid from the run's own top, and never past its bottom.
            var top = run.frame.minY + ((y - run.frame.minY) * 3).rounded() / 3
            if index == parts.count - 1 { top = min(top, max(run.frame.maxY - part.height, run.frame.minY)) }
            var text = ChatNativeLayout.Text(text: part.text, frame: CGRect(x: run.frame.minX, y: top, width: width, height: part.height),
                                             isHeader: run.isHeader)
            if index == 0 { text.spoken = run.text.string } else { text.continues = true }
            pieces.append(text)
            y += part.height + gap
        }
        return pieces
    }

    /// The character ranges of `text`'s lines at `width`, grouped into about `pieces` runs of
    /// whole lines of equal height (TextKit, as `ChatNativeLayout.lineCount`).
    static func lineGroups(_ text: NSAttributedString, width: CGFloat, pieces: Int) -> [NSRange] {
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        manager.usesFontLeading = false
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        let each = manager.usedRect(for: container).height / CGFloat(max(pieces, 1))
        var ranges: [NSRange] = []
        var start = 0, end = 0
        var top: CGFloat = 0
        manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) { rect, _, _, glyphs, _ in
            // This line would take the piece past its share: the piece ends before it.
            if rect.maxY - top > each, end > start {
                ranges.append(NSRange(location: start, length: end - start))
                start = end
                top = rect.minY
            }
            end = NSMaxRange(manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil))
        }
        if text.length > start { ranges.append(NSRange(location: start, length: text.length - start)) }
        return ranges
    }

    /// The lines of `text` in `range` as a label of their own draws them alone: without the line
    /// break that ended the last one (a label would draw an empty line after it), and with a
    /// first line that continues a paragraph indented as that paragraph's later lines are.
    static func piece(of text: NSAttributedString, _ range: NSRange) -> NSAttributedString {
        var range = range
        let string = text.string as NSString
        let more = NSMaxRange(range) < text.length
        if more, range.length > 1 {
            let end = string.character(at: NSMaxRange(range) - 1)
            if end == 0x0A || end == 0x0D || end == 0x2028 || end == 0x2029 {
                range.length -= 1
                if end == 0x0A, range.length > 1, string.character(at: NSMaxRange(range) - 1) == 0x0D { range.length -= 1 }
            }
        }
        let piece = text.attributedSubstring(from: range)
        guard range.location > 0, piece.length > 0 else { return piece }
        let before = string.character(at: range.location - 1)
        let continuesParagraph = !(before == 0x0A || before == 0x0D || before == 0x2028 || before == 0x2029)
        guard continuesParagraph, let style = piece.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
              style.firstLineHeadIndent != style.headIndent else { return piece }
        let first = (piece.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
        let fixed = NSMutableAttributedString(attributedString: piece)
        fixed.enumerateAttribute(.paragraphStyle, in: first) { value, range, _ in
            guard let value = value as? NSParagraphStyle, let copy = value.mutableCopy() as? NSMutableParagraphStyle else { return }
            copy.firstLineHeadIndent = value.headIndent
            fixed.addAttribute(.paragraphStyle, value: copy, range: range)
        }
        return fixed
    }
}
#endif
