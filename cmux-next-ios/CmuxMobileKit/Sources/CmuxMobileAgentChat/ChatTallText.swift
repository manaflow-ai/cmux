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
        let lines = Lines(run.text, width: width)
        let groups = lines.groups(Int((run.frame.height / stride).rounded(.up)))
        guard groups.count > 1 else { return [run] }
        // The one label draws its lines with no font leading, centered in its frame
        // (`ChatNativeLayout.measureDrawn`): each piece starts where its first line is in that
        // layout, so the space between two pieces is what the label puts between those two lines.
        let origin = run.frame.minY + max(0, (run.frame.height - lines.height) / 2)
        var pieces: [ChatNativeLayout.Text] = []
        for (index, group) in groups.enumerated() {
            let text = piece(of: run.text, group.range)
            let height = min(ChatNativeLayout.measureDrawn(text, width: width).height, limit)
            // On the pixel grid from the run's own top, and never past its bottom.
            var top = run.frame.minY + ((origin + group.top - run.frame.minY) * 3).rounded() / 3
            if index == groups.count - 1 { top = min(top, max(run.frame.maxY - height, run.frame.minY)) }
            if let before = pieces.last { top = max(top, before.frame.maxY) }
            var made = ChatNativeLayout.Text(text: text, frame: CGRect(x: run.frame.minX, y: top, width: width, height: height),
                                             isHeader: run.isHeader)
            if index == 0 { made.spoken = run.text.string } else { made.continues = true }
            pieces.append(made)
        }
        return pieces
    }

    /// `text`'s lines at a width, as a label lays them out (TextKit with no font leading, as
    /// `ChatNativeLayout.lineCount`).
    struct Lines {
        /// Each line's characters and where it starts and ends, from the text's top.
        private(set) var lines: [(range: NSRange, top: CGFloat, bottom: CGFloat)] = []
        /// The height of all the lines.
        private(set) var height: CGFloat = 0

        init(_ text: NSAttributedString, width: CGFloat) {
            let storage = NSTextStorage(attributedString: text)
            let manager = NSLayoutManager()
            manager.usesFontLeading = false
            let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
            container.lineFragmentPadding = 0
            manager.addTextContainer(container)
            storage.addLayoutManager(manager)
            manager.ensureLayout(for: container)
            var lines: [(range: NSRange, top: CGFloat, bottom: CGFloat)] = []
            manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) { rect, _, _, glyphs, _ in
                lines.append((manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil), rect.minY, rect.maxY))
            }
            self.lines = lines
            height = lines.last?.bottom ?? 0
        }

        /// The lines in about `count` runs of whole lines of equal height: each run's characters
        /// and where its first line starts.
        func groups(_ count: Int) -> [(range: NSRange, top: CGFloat)] {
            guard let first = lines.first, let last = lines.last else { return [] }
            let each = height / CGFloat(max(count, 1))
            var groups: [(range: NSRange, top: CGFloat)] = []
            var start = first.range.location, top = first.top
            var end = start
            for line in lines {
                // This line would take the run past its share: the run ends before it.
                if line.bottom - top > each, end > start {
                    groups.append((NSRange(location: start, length: end - start), top))
                    start = end
                    top = line.top
                }
                end = NSMaxRange(line.range)
            }
            let whole = NSMaxRange(last.range)
            if whole > start { groups.append((NSRange(location: start, length: whole - start), top)) }
            return groups
        }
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
