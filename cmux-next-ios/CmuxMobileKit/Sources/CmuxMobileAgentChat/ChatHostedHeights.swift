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
/// first build goes. A row gets a height only where its text is clearly on one line, so the rule
/// is the row's `minHeight`; anything else (a label near the row's width, an opened row, an
/// accessibility text size) is measured as before.
@MainActor
enum ChatHostedHeights {
    #if DEBUG
    /// `CMUX_MOBILE_CHAT_HEIGHT_CHECK=1`: each height given here is also measured off screen and
    /// compared (`ChatHostedCensus.checked`): the scroll bench's proof that the two agree.
    static let checks = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_HEIGHT_CHECK"] == "1"
    #endif

    /// Width a label must leave free to count as "clearly on one line": SwiftUI and TextKit may
    /// place a break a point apart.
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
        default:
            return nil
        }
    }

    private static func textWidth(_ string: String, _ font: UIFont) -> CGFloat {
        ceil(NSAttributedString(string: string, attributes: [.font: font]).size().width)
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
    /// first), the object on one line, a spinner; a 44 pt target on a 32 pt row.
    private static func runningTool(_ call: ACPToolCall, width: CGFloat, styles: NativeTextStyles, disclosures: ChatDisclosures) -> CGFloat? {
        guard call.isRunning, disclosures.isOpen("tool-\(call.id)") != true, !disclosures.isSettling("tool-\(call.id)") else { return nil }
        let font = styles.font(.subheadline)
        guard font.lineHeight <= 40 else { return nil }
        let verb = ToolWording().verb(call).0
        guard !verb.contains("\n"), 18 + 8 + textWidth(verb, font) + 8 + 4 + 8 + 24 + slack <= width else { return nil }
        return 32
    }

    /// `ToolGroupView` closed with a call running: its summary line (32 pt), 2 pt, the running
    /// call's own row.
    private static func runningGroup(_ calls: [ACPToolCall], width: CGFloat, styles: NativeTextStyles, disclosures: ChatDisclosures) -> CGFloat? {
        let key = "group-\(calls.first?.id ?? "")"
        guard let live = calls.last(where: \.isRunning), disclosures.isOpen(key) != true, !disclosures.isSettling(key) else { return nil }
        let font = styles.font(.subheadline)
        let summary = MacToolRun.label(calls)
        guard font.lineHeight <= 40, !summary.contains("\n"), 18 + 8 + textWidth(summary, font) + 8 + 4 + 8 + 12 + slack <= width,
              let row = runningTool(live, width: width, styles: styles, disclosures: disclosures) else { return nil }
        return 32 + 2 + row
    }
}
#endif
