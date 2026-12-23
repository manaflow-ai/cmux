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

    /// One under a call's line: its words after the call's icon until its host's stands there, on no card, as tall as its host says.
    static func gate(_ height: Double, runs: [String] = []) throws -> TranscriptItem {
        var item = try ReplyPictureTests.reply(#"[{"b":"c","as":"recovery","lang":"","code":"","label":"Open the garden's gate","live":{"id":"gate-1","h":\#(height)}}]"#)
        (item.id, item.title) = ("gate", MacAgentPaneMarks.roomed("", 0, whole: true, runs: runs))
        return item
    }

    /// What an extension draws under a call may be nothing: then it takes no room, and its host is still asked where it would be.
    @Test func oneUnderACallsLineIsAsTallAsItsHostSays() throws {
        func view(_ height: Double) throws -> MetalTranscriptNSView {
            let view = try PageLineTests.view([PageLineTests.line("a", "Listed the beds"), Self.gate(height), PageLineTests.line("b", "Watered them")])
            _ = view.surface.viewport.frame()
            return view
        }
        let none = try view(0), some = try view(22)
        let top = { (view: MetalTranscriptNSView) in view.surface.document.top(of: view.surface.document.firstBlock(ofItem: 2)) }
        #expect(top(some) - top(none) == 22)
        #expect(none.surface.liveCards.map(\.id) == ["gate-1"] && none.surface.liveCards.first?.rect.height == 0)
        let gate = some.surface.document, laid = gate.laidBlock(gate.firstBlock(ofItem: 1)).block
        let line = gate.laidBlock(gate.firstBlock(ofItem: 0)).block, icon = try #require(line.icons.first).rect
        #expect(laid.rects.isEmpty && laid.height == 22)
        // The words of the call's line begin where these do.
        let words = try #require(laid.glyphs.first).x, card = try #require(some.surface.liveCards.first)
        #expect(card.rect.height == 22 && CGFloat(words) - card.rect.minX >= 24 && CGFloat(words) - card.rect.minX < 26 && card.rect.minX <= icon.minX)
        #expect(card.shows == nil && card.opening == card.outer)
    }

    /// An opened run of calls scrolls in a box of its own: its host's card may only stand where that shows it whole, and a wheel over
    /// the card scrolls the box first.
    @Test func oneInAnOpenedRunShowsAsFarAsItsBox() throws {
        let steps = { (range: Range<Int>) in range.map { PageLineTests.line("s\($0)", "Bed \($0)", runs: ["run"]) } }
        let view = try PageLineTests.view([PageLineTests.line("run", "Used the garden", open: true)] + steps(0..<5) + [Self.gate(100, runs: ["run"])] + steps(5..<20))
        let surface = view.surface, viewport = surface.viewport, block = surface.document.firstBlock(ofItem: 6)
        viewport.setOffset(0, byReader: true)
        _ = surface.document.laidBlock(block)
        _ = viewport.frame()
        let first = try #require(surface.liveCards.first), box = try #require(viewport.boxEdges(ofBlock: block))
        let low = CGFloat(box.top), high = CGFloat(box.bottom)
        #expect(high - low == 224 && first.rect.height == 100)
        try #require(first.rect.minY > low && first.rect.minY < high - 24 && first.rect.maxY > high)
        // The box fades its last 24.
        let shown = ClosedRange(uncheckedBounds: (first.rect.minY, high)), clear = ClosedRange(uncheckedBounds: (first.rect.minY, high - 24))
        #expect(first.shows == shown && first.clear == clear)
        #expect(first.opening == CGRect(x: first.outer.minX, y: first.outer.minY, width: first.outer.width, height: high - 24 - first.outer.minY))
        #expect(surface.box(ofLiveCard: "gate-1", by: 10) == "run" && surface.box(ofLiveCard: "gate-1", by: -10) == nil)

        surface.scrollBox("run", by: Double(first.rect.minY - low) - 40)
        _ = viewport.frame()
        let whole = try #require(surface.liveCards.first)
        #expect(whole.rect.minY == low + 40 && whole.shows?.lowerBound == whole.rect.minY && whole.shows?.upperBound == whole.rect.maxY)
        #expect(whole.clear == whole.shows && whole.opening == whole.outer)
        #expect(surface.box(ofLiveCard: "gate-1", by: -10) == "run")

        // Out of the box, its host is told that nothing of it shows.
        surface.scrollBox("run", by: 10_000)
        _ = viewport.frame()
        let gone = try #require(surface.liveCards.first), shows = try #require(gone.shows)
        #expect(shows.lowerBound == shows.upperBound && gone.opening == nil && viewport.offset == 0)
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
