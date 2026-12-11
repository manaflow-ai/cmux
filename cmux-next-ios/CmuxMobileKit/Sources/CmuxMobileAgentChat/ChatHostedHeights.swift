#if os(iOS)
import CmuxMobileMarkdown
import UIKit

/// `devswitch.chat.nativeKinds` at `more`: the height of a SwiftUI row whose height its words
/// decide by one rule, from a text measure, with no view built to learn it.
///
/// The running turn's rows keep their SwiftUI views (a spinner, a label that shimmers, a clock):
/// what they draw is unchanged. Each was built twice on the main thread, once in the off-screen
/// sizer for its height (`ChatSteadyHeights.measure`) and once in its cell, every time it changed:
/// at each stream's start (the working line), at each call a tool group took or finished. Here the
/// first build goes. A row gets a height only where the lines its label wraps to are certain
/// (the same count with a few points more or less room) and fit its 44 pt target, so the height
/// is the row's `minHeight` rule; anything else (a label near a line break, three lines, an
/// opened row, an accessibility text size) is measured as before.
@MainActor
enum ChatHostedHeights {
    #if DEBUG
    /// `CMUX_MOBILE_CHAT_HEIGHT_CHECK=1`: each height given here is also measured off screen and
    /// compared (`ChatHostedCensus.checked`): the scroll bench's proof that the two agree.
    static let checks = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_HEIGHT_CHECK"] == "1"
    #endif

    /// Room a label must have to spare, or lack, for its line count to be certain: SwiftUI and
    /// TextKit may place a break a few points apart.
    private static let slack: CGFloat = 12

    /// `row`'s height in a column `width` wide (the cell's less its margins); nil: measure it.
    static func height(_ row: ChatRow, width: CGFloat, category: UIContentSizeCategory, disclosures: ChatDisclosures) -> CGFloat? {
        guard !category.isAccessibilityCategory, width > 120 else { return nil }
        let styles = NativeTextStyles(category: category)
        switch row.kind {
        case .working(let label, let since):
            return working(label, timed: since != nil, width: width, styles: styles)
        case .tool(let call), .edit(let call, _):
            return call.isRunning ? runningTool(call, width: width, styles: styles, disclosures: disclosures) : nil
        case .toolGroup(let calls, _):
            return runningGroup(calls, width: width, styles: styles, disclosures: disclosures)
        case .thought(let text, let isLive):
            return thought(text, isLive: isLive, id: row.id, width: width, styles: styles, disclosures: disclosures)
        default:
            return nil
        }
    }

    private static func textWidth(_ string: String, _ font: UIFont) -> CGFloat {
        ceil(NSAttributedString(string: string, attributes: [.font: font]).size().width)
    }

    /// The lines `string` wraps to in `width` (at most `atMost` of them count), where `margin`
    /// more or less width gives the same count (SwiftUI's own measure of the row's other parts is
    /// known here to a few points only); nil where it would not, or where a line is taller than
    /// the font's (an emoji, a script from a fallback font): that row is measured.
    private static func lines(_ string: String, _ font: UIFont, width: CGFloat, margin: CGFloat, atMost: Int? = nil) -> Int? {
        guard width - margin > 40 else { return nil }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let storage = NSTextStorage(string: string, attributes: [.font: font, .paragraphStyle: paragraph])
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        func count(_ width: CGFloat) -> Int? {
            let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
            container.lineFragmentPadding = 0
            while !manager.textContainers.isEmpty { manager.removeTextContainer(at: 0) }
            manager.addTextContainer(container)
            let glyphs = manager.numberOfGlyphs
            var index = 0, lines = 0
            while index < glyphs {
                var range = NSRange()
                let rect = manager.lineFragmentRect(forGlyphAt: index, effectiveRange: &range)
                guard rect.height <= font.lineHeight + abs(font.leading) + 1, range.length > 0 else { return nil }
                index = NSMaxRange(range)
                lines += 1
                if let atMost, lines >= atMost { return atMost }
            }
            return max(1, lines)
        }
        guard let wide = count(width + margin) else { return nil }
        if let atMost, wide >= atMost { return atMost }
        guard let tight = count(width - margin), tight == wide else { return nil }
        return tight
    }

    /// A disclosure header's height (`ToolRowView`, `ToolGroupView`): its label's lines in a 44 pt
    /// target, 6 pt of it in the gap above and 6 pt in the gap below. nil: the label's lines are
    /// taller than the target, or near a break.
    private static func header(_ label: String, _ font: UIFont, width: CGFloat, margin: CGFloat) -> CGFloat? {
        guard !label.contains("\n"), let lines = lines(label, font, width: width, margin: margin),
              CGFloat(lines) * (font.lineHeight + abs(font.leading)) <= 42 else { return nil }
        return 32
    }

    /// `ChatRowView`'s working line: a 22 pt spinner, 8 pt, the label in body and, from 5 s on, the
    /// time after it, in a row at least 28 pt tall.
    private static func working(_ label: String, timed: Bool, width: CGFloat, styles: NativeTextStyles) -> CGFloat? {
        let body = styles.font(.body)
        guard body.lineHeight <= 27, !label.contains("\n") else { return nil }
        var used = 22 + 8 + textWidth(label, body)
        if timed {
            let digits = UIFont.monospacedDigitSystemFont(ofSize: styles.font(.footnote).pointSize, weight: .regular)
            used += 6 + textWidth("· 59m 59s", digits)
        }
        return used + slack <= width ? 28 : nil
    }

    /// `ThoughtRow` where it is a SwiftUI row with a height its words decide: closed by the person,
    /// or with nothing to open (its header alone, 32 pt), or live and untouched: the header, 6 pt,
    /// and its newest words on at most three lines of subheadline, 26 pt in. A line of SwiftUI
    /// text is the font's line height, drawn on whole pixels or not: where the two give rows a
    /// point apart, the row is measured. Opened by the person it shows all its words: measured.
    private static func thought(_ text: String, isLive: Bool, id: String, width: CGFloat, styles: NativeTextStyles,
                                disclosures: ChatDisclosures) -> CGFloat? {
        let key = "thought-\(id)"
        let font = styles.font(.subheadline)
        guard !disclosures.isSettling(key), font.lineHeight <= 42 else { return nil }
        let chosen = disclosures.isOpen(key)
        if chosen == false || !DisclosureContent.opens(thought: text) { return 32 }
        guard chosen == nil, isLive,
              let lines = lines(DisclosureChoice.liveTail(of: text), font, width: width - 26, margin: 8, atMost: 3) else { return nil }
        let exact = ceil(32 + 6 + CGFloat(lines) * font.lineHeight)
        let onPixels = ceil(32 + 6 + CGFloat(lines) * ceil(font.lineHeight * 3) / 3)
        return exact == onPixels ? exact : nil
    }

    /// `ToolRowView` closed with its call running: the symbol column, the verb (it keeps its width
    /// first; the object beside it is one line, cut), a spinner. The verb's room is the row's less
    /// the symbol column (18 + 8), the object's least width and the spinner (taken as 14 and 18,
    /// give or take the margin) and the gaps between them.
    private static func runningTool(_ call: ACPToolCall, width: CGFloat, styles: NativeTextStyles, disclosures: ChatDisclosures) -> CGFloat? {
        guard call.isRunning, disclosures.isOpen("tool-\(call.id)") != true, !disclosures.isSettling("tool-\(call.id)") else { return nil }
        return header(ToolWording().verb(call).0, styles.font(.subheadline), width: width - 26 - 8 - 14 - 8 - 4 - 8 - 18, margin: 20)
    }

    /// `ToolGroupView` closed with a call running: its summary line, 2 pt, the running call's own
    /// row. The summary's room is the row's less the symbol column, the spacer's 4 pt, the chevron
    /// and the gaps between them.
    private static func runningGroup(_ calls: [ACPToolCall], width: CGFloat, styles: NativeTextStyles, disclosures: ChatDisclosures) -> CGFloat? {
        let key = "group-\(calls.first?.id ?? "")"
        guard let live = calls.last(where: \.isRunning), disclosures.isOpen(key) != true, !disclosures.isSettling(key),
              let summary = header(MacToolRun.label(calls), styles.font(.subheadline), width: width - 26 - 8 - 4 - 8 - 8, margin: slack),
              let row = runningTool(live, width: width, styles: styles, disclosures: disclosures) else { return nil }
        return summary + 2 + row
    }
}
#endif
