#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// A preview or a tour is a card only the page can draw: the reply keeps its room, and shows the page's picture of it while the
/// transcript moves. Before, it was its source as code.
@MainActor @Suite("The page's own cards in a reply")
struct LiveCardTests {
    static let source = "<p>Beds</p>"

    /// A card between two paragraphs, or first.
    static func reply(_ kind: String = "preview", height: Double = 214, first: Bool = false) -> String {
        let card = #"{"b":"c","as":"\#(kind)","lang":"html","label":"HTML","code":"<p>Beds</p>","live":{"id":"bed-1","h":\#(height)}}"#
        return "[" + (first ? "" : #"{"b":"p","i":"The beds:"},"#) + card + #",{"b":"p","i":"Water them."}]"#
    }

    /// The room is the page's card's: as tall, a paragraph's step under the words over it, and the card's own margins.
    @Test(arguments: [("preview", 12.0, 20.0), ("render", 12, 20), ("tour", 16, 16)]) func theRoomIsAsThePagesCard(kind: String, over: Double, under: Double) throws {
        let view = try ReplyPictureTests.view(Self.reply(kind), width: 800), blocks = ChartCardTests.blocks(view)
        try #require(blocks.count == 3)
        let card = try #require(blocks[1].block.rects.first?.rect), column = try #require(blocks[0].block.lines.first)
        #expect(card.height == 214 && blocks[1].block.pictures.map(\.frame) == [card.insetBy(dx: -1, dy: -1)] && blocks[1].block.pictures.first?.src == "live:bed-1")
        let top = blocks[1].y + Double(card.minY)
        #expect(top - blocks[0].y - Double(blocks[0].block.height) == over)
        #expect(blocks[2].y + Double(blocks[2].block.lines[0].top) - top - 214 == under, "\(column)")
        #expect(!blocks[1].block.glyphs.isEmpty)
        // The first block of a reply has no margin under it.
        let alone = ChartCardTests.blocks(try ReplyPictureTests.view(Self.reply(kind, first: true), width: 800))
        try #require(alone.count == 2)
        let foot = alone[0].y + Double(try #require(alone[0].block.rects.first).rect.maxY)
        #expect(alone[1].y + Double(alone[1].block.lines[0].top) - foot == 12)
    }

    /// Its host is asked for its picture and told where it is, and no more once it is over two screens away.
    @Test func itsHostKnowsWhereItIs() throws {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        var asked: [String] = []
        view.surface.onPicture = { asked.append($0) }
        view.setFrameSize(NSSize(width: 800, height: 600))
        let words = "[" + (0..<120).map { #"{"b":"p","i":"Bed \#($0)"}"# }.joined(separator: ",") + "]"
        var more = try ReplyPictureTests.reply(words)
        more.id = "b"
        view.setItems([try ReplyPictureTests.reply(Self.reply()), more])
        let viewport = view.surface.viewport
        viewport.setOffset(0, byReader: true)
        let card = try #require(ChartCardTests.blocks(view)[1].block.rects.first?.rect), y = ChartCardTests.blocks(view)[1].y
        #expect(asked == ["live:bed-1"])
        #expect(view.surface.liveCards == [.init(id: "bed-1", rect: card.offsetBy(dx: 0, dy: CGFloat(y)))])
        viewport.setOffset(100, byReader: true)
        _ = viewport.frame()
        #expect(view.surface.liveCards.map(\.rect.minY) == [card.minY + CGFloat(y) - 100])
        for (offset, count) in [(1_100.0, 1), (2_000, 0)] {
            viewport.setOffset(offset, byReader: true)
            _ = viewport.frame()
            #expect(view.surface.liveCards.count == count, "\(offset)")
        }
    }

    /// A picture of it takes no more room than the card, however large it is, and goes when the page's look changes.
    @Test func itsPictureFillsTheRoom() throws {
        let view = try ReplyPictureTests.view(Self.reply(), width: 800), before = ChartCardTests.blocks(view)[1].block.height
        view.surface.setPicture(try ReplyPictureTests.picture(1480, 428), size: CGSize(width: 740, height: 214), for: "live:bed-1")
        #expect(ChartCardTests.blocks(view)[1].block.height == before && view.surface.renderer.hasPicture("live:bed-1"))
        view.surface.dropLivePictures()
        #expect(!view.surface.renderer.hasPicture("live:bed-1"))
    }

    /// A copy across it writes its source as a fence, as across a chart.
    @Test func aCopyWritesItsSource() throws {
        let view = try ReplyPictureTests.view(Self.reply(), width: 800)
        let plain = try RichCopyTests.copy(of: view, from: "The beds", to: "Water them.").plain
        #expect(plain == "The beds:\n\n```html\n\(Self.source)\n```\n\nWater them.", "\(plain)")
        // One the page sent no source of is its title.
        let titled = try ReplyPictureTests.view(Self.reply("render").replacingOccurrences(of: Self.source, with: ""), width: 800)
        #expect(try RichCopyTests.copy(of: titled, from: "The beds", to: "Water them.").plain == "The beds:\n\nHTML\n\nWater them.")
    }
}
#endif
