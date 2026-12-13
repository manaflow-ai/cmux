#if os(iOS)
import CmuxMobileMarkdown
import UIKit

/// `devswitch.chat.nativeKinds` at `sized` or `more`: the height of a SwiftUI row whose height its
/// words decide by one rule, from a text measure, with no view built to learn it.
///
/// The rows keep their SwiftUI views (the steered message's bubble; the running turn's spinner, its
/// label that shimmers, its clock): what they draw is unchanged. Each was built twice on the main
/// thread, once in the off-screen sizer for its height (`ChatSteadyHeights.measure`) and once in
/// its cell, every time it changed: a steered message as its turn came into the list, the working
/// line at each stream's start, a tool group at each call it took or finished. Here the first
/// build goes. A row gets a height only where the lines its label wraps to are certain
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
        case .steer(let message):
            return steer(message, width: width, styles: styles)
        case .working(let label, let since):
            return working(label, timed: since != nil, width: width, styles: styles)
        case .tool(let call), .edit(let call, _):
            return call.isRunning ? runningTool(call, width: width, styles: styles, disclosures: disclosures) : nil
        case .toolGroup(let calls, _):
            return runningGroup(calls, width: width, styles: styles, disclosures: disclosures)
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

    /// `UserBubble` for the person's own steered message: body text 4 pt between lines, 11 pt above
    /// and below, in a bubble at most 80% of the cell (the column and its two 20 pt margins) wide;
    /// the row a whole number of points tall. SwiftUI moves a word down to a lone last word, which
    /// changes the lines' words and not their count. Its Show more fold is SwiftUI's guess from the
    /// text's length: a message near it is measured; so is one with an attachment or a quoted reply.
    private static func steer(_ message: SteeredMessage, width: CGFloat, styles: NativeTextStyles) -> CGFloat? {
        let text = message.text
        guard message.incoming == nil, message.attachments.isEmpty, NextStepAsk.replyQuote(text) == nil,
              !text.isEmpty, text.last?.isNewline != true, PromptFold.roughLines(text, chars: 34) <= PromptFold.lines - 2 else { return nil }
        let font = styles.font(.body)
        let room = min(UserBubble.maxWidth(in: width + 40), width) - 32
        guard let lines = lines(text, font, width: room, margin: 3), lines <= PromptFold.lines else { return nil }
        let words = CGFloat(lines) * font.lineHeight + CGFloat(lines - 1) * 4
        return ceil((words * 3).rounded(.up) / 3 + 22)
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

    /// `ToolRowView` closed with its call running: the symbol column, the verb (it keeps its width
    /// first; the object beside it is one line, cut), a spinner. The verb's room is the row's less
    /// the symbol column (18 + 8), the object's least width and the spinner (taken as 14 and 18,
    /// give or take the margin) and the gaps between them.
    private static func runningTool(_ call: ACPToolCall, width: CGFloat, styles: NativeTextStyles, disclosures: ChatDisclosures) -> CGFloat? {
        guard call.isRunning, disclosures.isOpen("tool-\(call.id)") != true, !disclosures.isSettling("tool-\(call.id)") else { return nil }
        // "Exit 2" beside the object takes room from the verb: not counted here, so measured.
        guard (call.exitCode ?? 0) == 0 else { return nil }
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
