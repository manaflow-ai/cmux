#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// The line over what came since the reader looked ("3 new messages"), as the page draws it (SinceDivider.tsx, unread.css): Metal
/// had none, so a reader back at a chat did not see where they had left it.
@MainActor @Suite("Unread line")
struct UnreadLineTests {
    static let news = MacAgentPanePageRow.News(label: "3 new messages", word: "New")

    /// The line, or a turn's header that has it, under a reply in a view `width` wide.
    static func view(_ kind: MacAgentPanePageRow.Kind, _ label: String, width: CGFloat) throws -> MetalTranscriptNSView {
        var row = MacAgentPanePageRow(kind: kind)
        (row.label, row.news, row.toggles) = (label, news, kind == .head)
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: width, height: 600))
        view.setItems([TranscriptItem(id: "a", role: .assistant, kind: .text, string: "The beds are wet."),
                       TranscriptItem(id: "new", role: .assistant, kind: .tool, title: MacAgentPaneMarks.roomed(row.title, 0, whole: true, runs: []), string: "")])
        return view
    }

    static func block(_ view: MetalTranscriptNSView) -> LaidBlock {
        let document = view.surface.document
        return document.laidBlock(document.firstBlock(ofItem: 1)).block
    }

    /// What VoiceOver reads of it.
    static func spoken(_ view: MetalTranscriptNSView) -> String? {
        view.surface.viewport.setOffset(0, byReader: true)
        return TranscriptAccessibilityItem.visible(view.surface.viewport.frame().blocks, document: view.surface.document, width: 800).last?.label
    }

    static func start(_ words: String, right: CGFloat) -> CGFloat {
        right - MacAgentPanePresenter.lineWidth(words, MacAgentPanePresenter().sinceFont)
    }

    @Test func itIsARuleWithItsWordsAtItsEnd() throws {
        let view = try Self.view(.note, "3 new messages", width: 800), block = Self.block(view)
        let start = Self.start("3 new messages", right: 784), middle = block.height - 8
        let rule = try #require(block.rects.first)
        #expect(block.rects.count == 1 && rule.color == MacColor.unread.index && rule.rect.height == 1 && rule.rect.midY == middle)
        #expect(rule.rect.minX == 30 && abs(rule.rect.maxX - (start - 8)) < 0.01, "\(rule.rect)")
        let words = try #require(block.glyphs.first)
        #expect(abs(CGFloat(words.x) - start) < 1 && CGFloat(words.y) == middle + 5, "\(words.x), \(words.y)")
        #expect(Self.spoken(view) == "Agent: 3 new messages")
    }

    /// 360 of column or less has no room for the long words, whose place the rule still leaves.
    @Test func aNarrowPaneHasTheShortWords() throws {
        let block = Self.block(try Self.view(.note, "3 new messages", width: 390))
        #expect(block.glyphs.count == 3)
        #expect(abs(CGFloat(try #require(block.glyphs.first).x) - Self.start("New", right: 374)) < 1)
        #expect(abs(try #require(block.rects.first).rect.maxX - Self.start("3 new messages", right: 374) + 8) < 0.01)
    }

    /// Over a turn's header it is the header's own rule and its line's end; a line too long for both is cut, never the news.
    @Test func aTurnsHeaderHasItAtItsEnd() throws {
        let view = try Self.view(.head, "Worked for 14m 32s", width: 800), block = Self.block(view)
        #expect(block.text == "Worked for 14m 32s" && block.controls.map(\.action) == ["toggle"])
        let rule = try #require(block.rects.last)
        #expect(rule.color == MacColor.unread.index && rule.rect.minX == 30 && rule.rect.maxX == 784)
        let start = Self.start("3 new messages", right: 784), line = try #require(block.lines.first)
        let words = view.surface.document.inked(block.glyphs).filter { CGFloat($0.x) > start - 1 }
        #expect(words.count == 12 && words.allSatisfy { CGFloat($0.y) == line.origin.y }, "\(words.count)")
        #expect(Self.spoken(view) == "Agent: 3 new messages. Worked for 14m 32s")

        let long = "Worked for 14m 32s on the beds of the north garden and those of the south one"
        let narrow = Self.block(try Self.view(.head, long, width: 320))
        #expect(narrow.text.hasSuffix("\u{2026}") && long.hasPrefix(narrow.text.dropLast()))
        let end = try #require(narrow.icons.first).rect.maxX
        #expect(end < Self.start("New", right: 304) && narrow.glyphs.suffix(3).allSatisfy { CGFloat($0.x) > end }, "\(end)")
    }
}
#endif
