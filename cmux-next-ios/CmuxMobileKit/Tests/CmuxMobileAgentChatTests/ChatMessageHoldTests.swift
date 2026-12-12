#if os(iOS)
import CmuxMobileDesign
import CmuxMobileMarkdown
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Aziz, 2026-12-10: an agent's message selects text on a hold; the person's own message opens a
/// menu (its time, Copy, Select Text, Share), and its Select Text selects the message in place.
@MainActor
@Suite struct ChatMessageHoldTests {
    static let environment = ChatNativeEnvironment(width: 350, category: .large, wrapCode: false)
    static let prompt = "Check the relay timings for the link"

    private func promptCell(menu: Bool) throws -> (UIWindow, ChatNativeRowCell) {
        let kind = ChatRow.Kind.prompt(text: Self.prompt, attachments: [], at: Date(), isLast: true)
        let layout = try #require(ChatNativeLayout.make(kind, id: "p", expanded: false, environment: Self.environment))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        let cell = ChatNativeRowCell(frame: CGRect(x: 0, y: 0, width: 390, height: layout.height))
        window.addSubview(cell)
        window.isHidden = false
        var actions = ChatNativeActions()
        if menu {
            actions.contextMenu = { selectText in
                ChatNativeRowActions.messageMenu(text: Self.prompt, at: Date(), selectText: selectText)
            }
        }
        cell.apply(layout, actions: actions)
        cell.layoutIfNeeded()
        return (window, cell)
    }

    /// The person's message has a long-press menu, under its time: Copy and Select Text first, Share.
    @Test func aSentMessageHasAMenuWithSelectText() throws {
        let (_, cell) = try promptCell(menu: true)
        #expect(cell.contentView.interactions.contains { $0 is UIContextMenuInteraction }, "a hold opens the message's menu")
        let menu = try #require(cell.bubbleMenu())
        #expect(menu.title.hasPrefix("Today, "), "the menu is headed by the message's time: \(menu.title)")
        let titles = menu.children.flatMap { ($0 as? UIMenu)?.children ?? [$0] }.compactMap { ($0 as? UIAction)?.title }
        #expect(titles == ["Copy", "Select Text", "Share"])
    }

    /// Select Text selects all of the message in place, with the stand-in text view; a hold on
    /// the bubble starts no selection of its own (the menu has it).
    @Test func selectTextSelectsTheWholeMessageInPlace() throws {
        let (window, cell) = try promptCell(menu: true)
        cell.selectMessageText()
        #expect(cell.isSelectingText)
        let standIn = try #require(Self.find(InPlaceTextSelection.identifier, in: window) as? UITextView)
        #expect(standIn.selectedRange == NSRange(location: 0, length: (Self.prompt as NSString).length), "the whole message is selected")
        #expect(standIn.text == Self.prompt)
    }

    /// A cell reused for an agent's row never runs a Select Text left from the message it showed.
    @Test func selectTextDoesNothingOnAnAgentRow() throws {
        let (window, cell) = try promptCell(menu: true)
        cell.prepareForReuse()
        let layout = try #require(ChatNativeLayout.make(.block(messageID: "m", block: MarkdownBlock(id: 0, kind: .paragraph("Ship it."))),
                                                        id: "m#0", expanded: false, environment: Self.environment))
        cell.apply(layout, actions: ChatNativeActions())
        cell.selectMessageText()
        #expect(!cell.isSelectingText)
        #expect(Self.find(InPlaceTextSelection.identifier, in: window) == nil)
    }

    /// An agent's paragraph has no menu: a hold selects its text (`NativeBlockParityTests`).
    @Test func anAgentParagraphHasNoMenu() throws {
        let layout = try #require(ChatNativeLayout.make(.block(messageID: "m", block: MarkdownBlock(id: 0, kind: .paragraph("Ship it."))),
                                                        id: "m#0", expanded: false, environment: Self.environment))
        let cell = ChatNativeRowCell(frame: CGRect(x: 0, y: 0, width: 390, height: layout.height))
        cell.apply(layout, actions: ChatNativeActions())
        #expect(!cell.hasBubbleMenu)
        #expect(!cell.contentView.interactions.contains { $0 is UIContextMenuInteraction })
    }

    /// Math, which the web renderer draws, is selected whole on a hold; its Copy takes the source.
    @Test func mathIsSelectedWholeAndCopiesItsSource() throws {
        #expect(MarkdownBlockRow.wholeBlockSource(.math("x^2")) == "$$\nx^2\n$$")
        #expect(MarkdownBlockRow.wholeBlockSource(.paragraph("With $p$ loss.")) == "With $p$ loss.")
        #expect(MarkdownBlockRow.wholeBlockSource(.paragraph("No math, $5 and $6.")) == nil)
        #expect(MarkdownBlockRow.wholeBlockSource(.heading(level: 2, text: "Plan")) == nil)

        let pasteboard = try #require(UIPasteboard(name: UIPasteboard.Name("cmux.test.mathCopy.\(UUID().uuidString)"), create: true))
        let view = WholeBlockSelectionView()
        view.pasteboard = pasteboard
        view.text = "$$\nx^2\n$$"
        view.copyText()
        #expect(pasteboard.string == "$$\nx^2\n$$")
    }

    static func find(_ identifier: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == identifier { return view }
        for sub in view.subviews { if let found = find(identifier, in: sub) { return found } }
        return nil
    }
}
#endif
