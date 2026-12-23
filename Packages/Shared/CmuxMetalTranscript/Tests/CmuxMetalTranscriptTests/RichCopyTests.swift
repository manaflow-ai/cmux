#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// Copying from a reply the page read puts on the clipboard what the page's own copy does (`selectionCopy.ts`,
/// `transcriptSelectionCopy.ts`, `mathCopy.ts`): the selection's elements as Markdown and clean HTML.
@MainActor @Suite("Copying the page's replies")
struct RichCopyTests {
    /// What Copy writes for the selection from the start of `first` to the end of `last` in a chat of `messages`.
    static func copy(_ messages: [[PageBlock]], from first: String, to last: String, role: TranscriptItem.Role = .assistant) throws -> TranscriptClipboard {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: 800, height: 600))
        view.setItems(messages.enumerated().map { TranscriptItem(id: "m\($0)", role: role, kind: .text, rich: PageReply($1).rich) })
        return try copy(of: view, from: first, to: last)
    }

    static func copy(of view: MetalTranscriptNSView, from first: String, to last: String) throws -> TranscriptClipboard {
        let document = view.surface.document
        func find(_ words: String, end: Bool) throws -> TranscriptPosition {
            for block in 0..<document.blockCount {
                let range = (document.displayText(block) as NSString).range(of: words)
                if range.location != NSNotFound { return TranscriptPosition(block: block, index: end ? NSMaxRange(range) : range.location) }
            }
            throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "no \(words)"])
        }
        return TranscriptSelection(anchor: try find(first, end: false), focus: try find(last, end: true)).clipboard(in: document)
    }

    static func copy(_ blocks: [PageBlock], from first: String, to last: String) throws -> TranscriptClipboard { try copy([blocks], from: first, to: last) }

    /// A selection inside one element is its words: a double click on a bold word, a link or inline code copies the word.
    /// Across elements each keeps its marks, which hug their words.
    @Test func wordsKeepTheMarksTheSelectionGoesAcross() throws {
        let line: [PageBlock] = [.paragraph(["Water ", PageSpan("the north bed ", f: 1), "and ", PageSpan("rake", f: 8), " it, see ",
                                             PageSpan("the almanac", href: "https://example.com/almanac", chip: "web"), "."])]
        #expect(try Self.copy(line, from: "north", to: "north").plain == "north")
        #expect(try Self.copy(line, from: "rake", to: "rake").plain == "rake")
        #expect(try Self.copy(line, from: "almanac", to: "almanac").plain == "almanac")
        let across = try Self.copy(line, from: "Water", to: "almanac")
        #expect(across.plain == "Water **the north bed** and `rake` it, see [the almanac](https://example.com/almanac)")
        #expect(across.html == "Water <strong>the north bed </strong>and <code>rake</code> it, see <a href=\"https://example.com/almanac\">the almanac</a>")
        // One mark over several words is one mark.
        let nested: [PageBlock] = [.paragraph([PageSpan("dig ", f: 2), PageSpan("deep", f: 3), PageSpan(" beds", f: 2), " and ", PageSpan("weed", f: 4)])]
        #expect(try Self.copy(nested, from: "dig", to: "weed").plain == "*dig **deep** beds* and ~~weed~~")
    }

    @Test func listsKeepTheirNumbersAndNesting() throws {
        let list: [PageBlock] = [.paragraph("Do:"), .list(first: 3, items: [
            PageListItem("rake"), PageListItem("water", children: [.list(first: nil, items: [PageListItem("north"), PageListItem("south")])]), PageListItem("prune"),
        ]), .paragraph("Then rest.")]
        #expect(try Self.copy(list, from: "Do:", to: "rest.").plain == "Do:\n\n3. rake\n4. water\n   - north\n   - south\n5. prune\n\nThen rest.")
        #expect(try Self.copy(list, from: "Do:", to: "rest.").html
            == "<p>Do:</p><ol start=\"3\"><li>rake</li><li>water<ul><li>north</li><li>south</li></ul></li><li>prune</li></ol><p>Then rest.</p>")
        // In one list the first selected item keeps its number, in one item its words are all there is.
        #expect(try Self.copy(list, from: "water", to: "prune").plain == "4. water\n   - north\n   - south\n5. prune")
        #expect(try Self.copy(list, from: "south", to: "south").plain == "south")
        #expect(try Self.copy(list, from: "north", to: "south").plain == "- north\n- south")
    }

    @Test func quotesTablesAndHeadingsAreWrittenAsMarkdown() throws {
        let blocks: [PageBlock] = [.heading(2, "Beds"), .quote([.paragraph("Water early."), .list(first: nil, items: [PageListItem("twice")])]),
                                   .table(PageTable(align: nil, head: ["Bed", "Plants"], rows: [["a|b", [PageSpan("12", f: 1)]]])), .rule, .paragraph("Done.")]
        let copy = try Self.copy(blocks, from: "Beds", to: "Done.")
        #expect(copy.plain == "## Beds\n\n> Water early.\n>\n> - twice\n\n| Bed | Plants |\n| --- | --- |\n| a\\|b | **12** |\n\n---\n\nDone.")
        #expect(copy.html == "<h2>Beds</h2><blockquote><p>Water early.</p><ul><li>twice</li></ul></blockquote><table><tr><th>Bed</th><th>Plants</th></tr>"
            + "<tr><td>a|b</td><td><strong>12</strong></td></tr></table><hr><p>Done.</p>")
        // From a table's second cell on.
        #expect(try Self.copy(blocks, from: "12", to: "Done.").plain == "| **12** |\n| --- |\n\n---\n\nDone.")
    }

    /// A named app link copies as the link, a file's chip as its name, a picture as nothing.
    @Test func chipsCopyAsThePageWritesThem() throws {
        var place = PageSpan("Water the beds", href: "cmux://session/chat-1", chip: "place", icon: "agent:codex")
        place.copy = "cmux://session/chat-1"
        let file = PageSpan("north.md", chip: "path", icon: "file", press: "path::/garden/north.md")
        let picture = PagePicture(src: "/garden/shed.png", alt: "The shed")
        let blocks: [PageBlock] = [.paragraph(["Open ", place, " and ", file, "."]), .pictures([picture], compare: false), .paragraph("Done.")]
        #expect(try Self.copy(blocks, from: "Open", to: "Done.").plain == "Open cmux://session/chat-1 and north.md.\n\nDone.")
        // Part of the link's title is the whole link.
        #expect(try Self.copy(blocks, from: "beds", to: "north.md").plain == "cmux://session/chat-1 and north.md")
    }

    /// A selection in one reply with an equation is its lines, each equation as its TeX.
    @Test func equationsCopyAsTheirTeX() throws {
        var sum = PageSpan("\\(a + b\\)")
        sum.tex = "a + b"
        let blocks: [PageBlock] = [.paragraph(["It is ", sum, " wide."]), .math("c^2"), .list(first: nil, items: [PageListItem("so")])]
        #expect(try Self.copy(blocks, from: "It is", to: "so").plain == "It is $a + b$ wide.\n$$c^2$$\nso")
        #expect(try Self.copy([blocks, [.paragraph("Yes.")]], from: "It is", to: "Yes.").plain == "It is $a + b$ wide.\n\n$$c^2$$\n\n- so\n\nYes.")
    }

    /// Across messages a code card copies whole, fenced; inside one the page's own copy writes it as drawn. A prompt drawn as
    /// Markdown copies as a reply does.
    @Test func codeAndPromptsCopyByWhereTheSelectionGoes() throws {
        let card = PageBlock.code(PageCode(lang: "swift", code: "let beds = 4\nlet paths = 3", open: nil, label: "Swift", wrap: false, panel: nil, as: nil))
        let messages: [[PageBlock]] = [[.paragraph("First:"), card, .paragraph("Next.")], [.paragraph("Yes.")]]
        #expect(try Self.copy(messages, from: "First:", to: "Yes.").plain == "First:\n\n```swift\nlet beds = 4\nlet paths = 3\n```\n\nNext.\n\nYes.")
        #expect(try Self.copy(messages, from: "First:", to: "Next.").plain.contains("let beds = 4\nlet paths = 3"))
        let prompt = try Self.copy([[.list(first: nil, items: [PageListItem("rake"), PageListItem("water")])]], from: "rake", to: "water", role: .user)
        #expect(prompt.plain == "- rake\n- water")
    }
}
#endif
