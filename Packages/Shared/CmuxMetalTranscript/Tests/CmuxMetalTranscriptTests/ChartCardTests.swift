#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// A chart or a diagram of a reply is the page's card with the picture the page drew (DiagramBlock.tsx, conversation.css
/// `.cv-diagram`). Before, it was its source as code.
@MainActor @Suite("Charts in a reply")
struct ChartCardTests {
    static let source = "graph TD\n  Seed --> Leaf"
    static let tools = #"[{"id":"code","label":"Code"},{"id":"expand","label":"Expand","icon":"view.expand"},{"id":"save","label":"Save","icon":"action.save"}]"#

    /// A chart between two paragraphs, `more` after its label and picture.
    static func reply(_ more: String = "", label: String = "") -> String {
        let code = #""b":"c","as":"chart","lang":"mermaid","code":"graph TD\n  Seed --> Leaf""#
        return #"[{"b":"p","i":"The plan:"},{\#(code)\#(label),"chart":{"label":"mermaid","pic":"chart-1","tools":\#(tools)\#(more)}},{"b":"p","i":"Water it."}]"#
    }

    static func blocks(_ view: MetalTranscriptNSView) -> [(y: Double, block: LaidBlock)] {
        view.surface.viewport.frame().blocks.map { ($0.y, $0.block) }
    }

    /// The card stands 20 from the words over it and 20 over the next ones, and the picture under its bar in the middle, as the page
    /// asks for it; until its size is known the card has its least height.
    @Test func theCardHoldsThePagesPicture() throws {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        var asked: [String] = []
        view.surface.onPicture = { asked.append($0) }
        view.setFrameSize(NSSize(width: 800, height: 600))
        view.setItems([try ReplyPictureTests.reply(Self.reply())])
        let waiting = Self.blocks(view)
        #expect(asked == ["sent:chart-1"] && waiting.count == 3)
        let words = try #require(waiting.first?.block), card = try #require(waiting.dropFirst().first)
        let ring = try #require(card.block.rects.first { $0.strokeWidth == 1 })
        #expect(ring.rect.minX == 30 && ring.rect.height == 148 && ring.radius == 8)
        #expect(card.y + Double(ring.rect.minY) - Double(words.height) - waiting[0].y == 20)
        #expect(card.block.pictures.map(\.sized) == [false])

        view.surface.setPicture(try ReplyPictureTests.picture(40, 30), size: CGSize(width: 400, height: 300), for: "sent:chart-1")
        let shown = Self.blocks(view), drawn = try #require(shown[1].block.pictures.first)
        let outer = try #require(shown[1].block.rects.first { $0.strokeWidth == 1 }).rect
        #expect(drawn.sized && drawn.frame.size == CGSize(width: 400, height: 300))
        #expect(abs(drawn.frame.midX - outer.midX) < 0.01 && drawn.frame.minY == outer.minY + 40 && outer.height == 28 + 24 + 300 + 6.75)
        #expect(shown[1].block.height == outer.maxY && shown[2].block.lines.first?.top == 20)
        #expect(asked == ["sent:chart-1"])
    }

    /// One wider than the card is as wide as the card's inside, and keeps its shape.
    @Test func aWideChartIsNoWiderThanItsCard() throws {
        let view = try ReplyPictureTests.view(Self.reply(#","w":2000,"h":500"#), width: 800)
        view.surface.setPicture(try ReplyPictureTests.picture(40, 10), size: CGSize(width: 2000, height: 500), for: "sent:chart-1")
        let block = Self.blocks(view)[1].block, drawn = try #require(block.pictures.first), outer = try #require(block.rects.first { $0.strokeWidth == 1 }).rect
        #expect(drawn.frame.minX == outer.minX + 12 && drawn.frame.maxX == outer.maxX - 12 && abs(drawn.frame.width / drawn.frame.height - 4) < 0.001)
    }

    /// Its buttons send the page's own actions, and so does a click on the picture.
    @Test func itsButtonsAreThePages() throws {
        let block = Self.blocks(try ReplyPictureTests.view(Self.reply(), width: 800))[1].block
        #expect(Set(block.controls.map(\.action)) == ["block:1:code", "block:1:expand", "block:1:save"])
        #expect(block.controls.filter { !$0.label.isEmpty }.map(\.label) == ["Code", "Expand", "Save"])
        let bar = try #require(block.controls.first { $0.label == "Save" }).rect, picture = try #require(block.controls.first { $0.label.isEmpty })
        #expect(picture.action == "block:1:expand" && picture.rect.minY >= bar.maxY && picture.rect.height == 120)
        // An icon stands on the words' baseline, 3 under its button's top.
        #expect(block.icons.map { $0.rect.minY - bar.minY } == [3, 3])
    }

    /// The source, once the reader opens it or when there is no picture, stands under the bar as the card's lower part.
    @Test(arguments: [#","code":true"#, #","error":"Not drawn:\n   line 2""#]) func theSourceStandsInTheCard(more: String) throws {
        let failed = more.contains("error"), view = try ReplyPictureTests.view(Self.reply(more, label: #","label":"Mermaid","wrap":false"#), width: 800)
        let blocks = Self.blocks(view)
        // Words, the bar, two lines of source, words.
        #expect(blocks.count == 5 && blocks.allSatisfy { $0.block.pictures.isEmpty })
        #expect(blocks[1].block.text == (failed ? "Not drawn: line 2" : ""))
        #expect(blocks[2].block.text == "graph TD" && blocks[3].block.text == "  Seed --> Leaf")
        let bar = try #require(blocks[1].block.rects.first { $0.color == MacColor.card.index }).rect
        let foot = blocks[1].y + Double(blocks[1].block.height), top = try #require(blocks[2].block.rects.first), last = try #require(blocks[3].block.rects.first)
        #expect(foot == blocks[2].y && top.rect.minY == 0 && top.rect.minX == bar.minX && top.rect.width == bar.width)
        #expect(top.radius == 0 && last.radius == 8 && last.corners == 12)
        #expect(Double(blocks[1].block.height - bar.maxY) == (failed ? 38.75 : 0))
        // The card's ring goes round the bar and down beside the reason; its foot is the source's, one line between the two.
        let ring = try #require(blocks[1].block.rects.first { $0.strokeWidth == 1 })
        #expect(ring.corners == 3 && ring.rect.minY == bar.minY && ring.rect.maxY == blocks[1].block.height + 1)
        let line = try #require(blocks[2].block.rects.last)
        #expect(line.rect == CGRect(x: top.rect.minX + 1, y: 0, width: top.rect.width - 2, height: 1) && line.color == MacColor.cardRing.index)
    }

    /// Under the bar two rings lie on each other at the card's sides and its foot (webviews at 1x: 197 of 255 in light, 80 in dark, where one
    /// is 219 and 61).
    @Test(arguments: [(false, 197), (true, 80)]) func itsRingsAreDrawnTwice(dark: Bool, level: Int) {
        let color = MacAgentPanePresenter().palette(dark: dark)[MacColor.ringTwice.index]
        #expect(abs(Int((color.r * 255).rounded()) - level) <= 1 && color.a == 1, "\(color)")
    }

    /// A copy across a chart writes its source as a fence; the page's own leaves the drawing out. Its source once opened is a code card,
    /// which in one message the page copies as it shows: its label, then its lines.
    @Test(arguments: [false, true]) func aCopyWritesItsSource(opened: Bool) throws {
        let written = opened ? "Chart source\n\n\n\(Self.source)\n" : "```mermaid\n\(Self.source)\n```\n\n"
        let view = try ReplyPictureTests.view(Self.reply(opened ? #","code":true"# : "", label: #","label":"Chart source""#), width: 800)
        let plain = try RichCopyTests.copy(of: view, from: "The plan", to: "Water it.").plain
        #expect(plain == "The plan:\n\n" + written + "Water it.", "\(plain)")
    }

    /// The press on Code changes the card alone: the words under it keep their layout and the reader their place.
    @Test func openingTheSourceChangesItsCardAlone() throws {
        var reply = try JSONDecoder().decode(PageReply.self, from: Data(Self.reply().utf8))
        let open = try JSONDecoder().decode(PageReply.self, from: Data(Self.reply(#","code":true"#).utf8))
        let change = reply.replace(1..<2, with: [open.blocks[1]])
        // The block after it is given its room again, and is the same words.
        #expect(change.range == 1..<3 && change.text.leaves.count == 3 && change.same == 2)
        #expect(change.now(2) == 3 && change.now(0) == 0)
        #expect(reply.rich == open.rich)
    }
}
#endif
