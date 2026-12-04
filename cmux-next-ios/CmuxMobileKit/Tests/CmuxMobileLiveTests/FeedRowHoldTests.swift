#if os(iOS)
import CmuxAgentQuestion
import CmuxMobileAgentChat
@testable import CmuxMobileFeed
import CmuxMobileDesign
import CmuxMobileMarkdown
import Testing
import UIKit

/// A hold on a Feed row's content (Aziz, 2026-11-23: the row's menu is its ••• button; a hold works
/// on the content): a link's menu opens it as a tap does, in the person's language, a link in a
/// table has that menu too, and a question card's prompt selects in place as the row's text does.
@MainActor
@Suite struct FeedRowHoldTests {
    static let width = 393

    /// What the row asked of its list.
    final class Spy: FeedRowCellDelegate {
        var opened: [String] = []
        func rowOpen(_ id: String) { opened.append(id) }
        func rowToggleExpanded(_ id: String) {}
        func rowToggleQuote(_ id: String) {}
        func rowToggleReply(_ id: String) {}
        func rowReplyDraft(_ id: String, _ text: String) {}
        func rowSendReply(_ id: String) {}
        func rowCopy(_ id: String) {}
        func rowShare(_ id: String, from source: UIView) {}
        func rowRespond(_ id: String, optionID: String) {}
        func rowDecline(_ id: String) {}
        func rowQuestion(_ id: String, _ input: AgentQuestionCardState.Input) {}
        func rowCodeExpand(_ id: String) {}
        func rowCopyCommand(_ id: String) {}
        func rowMenu(_ id: String) -> UIMenu { UIMenu(children: []) }
        func rowWebHeight(_ id: String, _ height: CGFloat) {}
        var rowsSettled: Bool { true }
    }

    static func mock(_ id: String) throws -> FeedItem {
        try #require(FeedStore.mockItems(now: Date()).first { $0.id == id })
    }

    /// A row cell showing `item`, in a window, with `spy` as its list.
    static func cell(_ item: FeedItem, spy: Spy) -> (FeedRowCell, UIWindow) {
        let category = UIContentSizeCategory.large
        let key = FeedRowKey(item: item, state: FeedRowState(), width: width, textSize: category.rawValue)
        let layout = FeedRowLayout.make(key, styles: NativeTextStyles(category: category), scale: 3)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: CGFloat(width), height: max(800, layout.height)))
        let cell = FeedRowCell(style: .default, reuseIdentifier: FeedRowCell.reuseID)
        cell.delegate = spy
        cell.frame = CGRect(x: 0, y: 0, width: CGFloat(width), height: layout.height)
        window.addSubview(cell)
        window.isHidden = false
        cell.apply(layout, item: item)
        window.layoutIfNeeded()
        return (cell, window)
    }

    /// Open Link on a file link (a path, `file://`) opens its event, whose chat previews the file,
    /// as a tap on the link does. It was handed to the system, which opens nothing.
    @Test func openLinkOnAFileLinkOpensItsEvent() throws {
        let spy = Spy()
        let (cell, window) = Self.cell(try Self.mock("f-pricing"), spy: spy)
        defer { window.isHidden = true }
        cell.openLink(URL(fileURLWithPath: "/Users/me/cmux/Package.swift"))
        cell.openLink(try #require(URL(string: "Sources/CmuxMobileFeed/FeedRowCell.swift")))
        #expect(spy.opened == ["f-pricing", "f-pricing"])
    }

    /// A link's hold menu is the chat's, in the person's language (the chat's strings).
    @Test func theLinkMenuIsInThePersonsLanguage() throws {
        let shipped = ChatLinkMenu.strings
        defer { ChatLinkMenu.strings = shipped }
        let japanese = try #require(shipped.path(forResource: "ja", ofType: "lproj").flatMap(Bundle.init(path:)),
                                    "the chat's strings ship in Japanese")
        ChatLinkMenu.strings = japanese
        let url = try #require(URL(string: "https://cmux.com"))
        var opened: [URL] = []
        let rows = FeedRowCell.linkMenu(url) { opened.append($0) }.compactMap { $0 as? UIAction }
        #expect(rows.map(\.title) == ["リンクを開く", "リンクをコピー"])
    }

    /// A hold on a question card's prompt selects it, as on the row's text. The option rows and
    /// buttons are controls, and the pager and the "Choose any" hint are the app's captions: none select.
    @Test func aQuestionsPromptSelectsInPlace() throws {
        let spy = Spy()
        let item = try Self.mock("f-question")
        guard case .question(let question) = item.kind else { Issue.record("f-question asks"); return }
        let prompt = try #require(question.items.first?.prompt)
        let (cell, window) = Self.cell(item, spy: spy)
        defer { window.isHidden = true }
        let texts = cell.selectableLabels.compactMap { $0.attributedText?.string }
        #expect(texts.contains(prompt), "the prompt is selectable; got \(texts)")
        for option in question.items.first?.options ?? [] {
            #expect(!texts.contains(option.label), "an option row is a button, not text to select")
        }
        #expect(!texts.contains("1 of \(question.items.count)") && !texts.contains("Choose any"))
    }

    /// A link in a table: `link(at:)` finds it (so a hold shows its menu and a tap opens it), in the
    /// table's own coordinates when the table is scrolled sideways.
    @Test func aLinkInATableIsFound() throws {
        let href = "https://cmux.com/lighthouse"
        let markdown = """
        | Check | Report | Notes |
        | --- | --- | --- |
        | Lighthouse | [Lighthouse report](\(href)) | stays at 98 on every page we measured this week |
        """
        let width: CGFloat = 320
        let layout = NativeMarkdownLayout.make(markdown: markdown, width: width, styles: NativeTextStyles(category: .large))
        let view = NativeMarkdownView(frame: CGRect(x: 0, y: 0, width: width, height: layout.height))
        view.apply(layout)
        view.layoutIfNeeded()
        let points = stride(from: 0.0, to: layout.height, by: 2).flatMap { y in
            stride(from: 0.0, to: Double(width), by: 2).map { CGPoint(x: $0, y: y) }
        }
        let hit = try #require(points.first { view.link(at: $0)?.absoluteString == href }, "the table's link is found under a press")
        #expect(view.link(at: CGPoint(x: 2, y: 2)) == nil, "the header is not a link")
        // Scrolled sideways, the link moves left with the table.
        let table = try #require(view.subviews.compactMap { $0 as? UIScrollView }.first)
        #expect(table.contentSize.width > table.bounds.width, "the table is wider than the row")
        table.contentOffset.x = 30
        #expect(view.link(at: CGPoint(x: hit.x - 30, y: hit.y))?.absoluteString == href)
    }
}
#endif
