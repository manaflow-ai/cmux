#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// What a prompt and a turn's footer show under the pointer: its buttons and when it was sent, as measured in React's page
/// (verify/react-hover.md on 5df53f70, 1x). Without them a message could not be copied, edited or forked from in Metal.
@MainActor @Suite("A row's buttons")
struct OfferTests {
    typealias Line = PageLineTests
    private static let now = 1_760_000_000_000.0

    static func rows(_ surface: TranscriptSurface, _ now: Double) -> [(blocks: Range<Int>, ink: Float)] {
        surface.reveal.inks(now, cards: false) { surface.document.blocks(of: $0) }
    }

    private static func prompt(_ id: String = "ask", _ words: String = "Water the north bed first, please.", place: RowOffer.Place? = .under(2)) -> TranscriptItem {
        var item = TranscriptItem(id: id, role: .user, kind: .text, string: words)
        item.offer = place.map { place in
            RowOffer([.init(id: "copy", icon: "action.copy", label: "Copy"), .init(id: "fork", icon: "action.fork", label: "Fork from here", isOff: true),
                      .init(id: "bookmark", icon: "tabgroup.save", label: "Bookmark", isOn: true)], at: now - 2 * 3_600_000 - 5000, place: place)
        }
        return item
    }

    private static func said(_ id: String, _ words: String = "The north bed is watered.") -> TranscriptItem {
        TranscriptItem(id: id, role: .assistant, kind: .text, string: words)
    }

    private static func view(_ items: [TranscriptItem]) throws -> MetalTranscriptNSView {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: 800, height: 600))
        view.surface.document.clock = { now }
        view.setItems(items)
        let document = view.surface.document
        for block in 0..<document.blockCount { _ = document.laidBlock(block) }
        view.surface.viewport.setOffset(0, byReader: true)
        _ = view.surface.viewport.frame()
        return view
    }

    /// The prompt's bubble in the view, and its last block with where that starts.
    private static func bubble(_ view: MetalTranscriptNSView, item: Int = 0) throws -> (rect: CGRect, last: LaidBlock, top: CGFloat) {
        let document = view.surface.document, blocks = document.itemRange(ofItem: item)
        let first = document.laidBlock(blocks.lowerBound).block, last = document.laidBlock(blocks.upperBound - 1).block
        let fills = first.rects.filter { $0.color == MacColor.bubble.index }
        let fill = try #require(fills.first).rect
        let from = CGFloat(document.top(of: blocks.lowerBound)), end = CGFloat(view.surface.viewport.end(of: blocks.upperBound - 1))
        return (CGRect(x: fill.minX, y: from + fill.minY, width: fill.width, height: end - from - fill.minY), last, end - last.height)
    }

    /// Three squares of 24 side by side, the last one's glyph on the bubble's edge, 2 under the bubble in a line of 28; the words
    /// end 2 before the first.
    @Test func aPromptsButtonsStandUnderItsBubble() throws {
        let view = try Self.view([Self.prompt(), Self.said("a")]), (bubble, last, top) = try Self.bubble(view)
        #expect(bubble.maxX == 784)
        let boxes = last.controls.map { $0.rect.offsetBy(dx: -bubble.maxX, dy: top - bubble.maxY) }
        #expect(boxes == [CGRect(x: -68, y: 2, width: 24, height: 28), CGRect(x: -44, y: 2, width: 24, height: 28), CGRect(x: -20, y: 2, width: 24, height: 28)])
        let glyphs = last.icons.map { $0.rect.offsetBy(dx: -bubble.maxX, dy: top - bubble.maxY) }
        #expect(glyphs == [CGRect(x: -64, y: 8, width: 16, height: 16), CGRect(x: -40, y: 8, width: 16, height: 16), CGRect(x: -16, y: 8, width: 16, height: 16)])
        #expect(last.icons.map(\.isDim) == [false, true, false] && last.controls.map(\.isOff) == [false, true, false])
        let words = last.glyphs.filter(\.revealsOnHover)
        let end = try #require(words.last), foot = CGFloat(end.y) + top - bubble.maxY
        #expect(foot == 20, "\(foot)")
        let right = CGFloat(end.x) + MacAgentPanePresenter.lineWidth("o", MacAgentPanePresenter().timeFont) - bubble.maxX
        #expect(abs(right + 70) < 0.6, "\(right)")
        #expect(last.controls.map(\.label) == ["Copy", "Fork from here", "Bookmark"] && last.controls.map(\.radius) == [9, 9, 9])
    }

    /// They take no room: nothing stands elsewhere for them, whether they show or not.
    @Test func aPromptsButtonsMoveNothing() throws {
        let rest = [Self.said("a"), Self.prompt("ask2", "And the shed?", place: nil), Self.said("b")]
        let with = try Self.view([Self.prompt()] + rest).surface, without = try Self.view([Self.prompt(place: nil)] + rest).surface
        func tops(_ document: TranscriptDocument) -> [Double] { (0..<document.blockCount).map { document.top(of: $0) } + [document.totalHeight] }
        let before = tops(with.document)
        #expect(before == tops(without.document))
        with.hover(at: CGPoint(x: 700, y: 50), now: 0)
        _ = with.viewport.frame()
        #expect(!Self.rows(with, 0).isEmpty && tops(with.document) == before)
    }

    /// The prompt has the pointer over its whole row, then under the bubble as far as its buttons go, 30 down (react-hover.md 2a).
    @Test func theWayToAPromptsButtonsIsThePrompts() throws {
        let view = try Self.view([Self.prompt(), Self.said("a")]), bubble = try Self.bubble(view).rect, viewport = view.surface.viewport
        let on: [(CGFloat, CGFloat)] = [(30, bubble.midY), (40, bubble.midY), (bubble.minX + 1, bubble.maxY + 1), (bubble.minX + 1, bubble.maxY + 29.5),
                                        (787, bubble.maxY + 25), (700, bubble.maxY + 29.5), (791, bubble.maxY - 1.75)]
        for (x, y) in on { #expect(viewport.item(at: CGPoint(x: x, y: y)) == 0, "\(x), \(y - bubble.maxY)") }
        let off: [(CGFloat, CGFloat)] = [(28, bubble.midY), (786, bubble.midY), (bubble.minX - 2, bubble.maxY + 25), (789, bubble.maxY + 25),
                                         (700, bubble.maxY + 30.5), (793, bubble.maxY - 1.75)]
        for (x, y) in off { #expect(viewport.item(at: CGPoint(x: x, y: y)) != 0, "\(x), \(y - bubble.maxY)") }
        // And its buttons are pressed there, but not the one that is off.
        func pressed(_ x: CGFloat) -> PlacedControl? {
            viewport.control(at: CGPoint(x: bubble.maxX + x, y: bubble.maxY + 16)).flatMap { view.surface.document.control($0)?.1 }
        }
        #expect(pressed(-56)?.action == "copy" && pressed(-32)?.isOff == true && pressed(-8)?.action == "bookmark")
        #expect(pressed(-90) == nil)
    }

    /// Over the running turn's line they are 4 higher, and so is where the pointer still counts (react-hover.md 2b).
    @Test func overTheLiveLineAPromptsButtonsAreHigher() throws {
        let view = try Self.view([Self.prompt(place: .under(-2)), Self.said("a")]), (bubble, last, top) = try Self.bubble(view)
        #expect(last.controls.allSatisfy { $0.rect.minY + top == bubble.maxY - 2 })
        let viewport = view.surface.viewport
        for (x, y) in [(700, 26), (bubble.minX + 1, 23.5), (787, 15)] as [(CGFloat, CGFloat)] {
            #expect(viewport.item(at: CGPoint(x: x, y: bubble.maxY + y - 0.25)) == 0, "\(x), \(y)")
        }
        for (x, y) in [(700, 26.5), (bubble.minX + 1, 24.5)] as [(CGFloat, CGFloat)] {
            #expect(viewport.item(at: CGPoint(x: x, y: bubble.maxY + y)) != 0, "\(x), \(y)")
        }
    }

    /// Under a folded prompt too, below the bubble that ends in Show more.
    @Test func aFoldedPromptsButtonsStandUnderItsBubble() throws {
        var item = try PromptPieceTests.long(30)
        item.offer = Self.prompt().offer
        let view = try Self.view([item, Self.said("a", String(repeating: "The north bed is watered.\n\n", count: 40))]), document = view.surface.document
        let next = document.top(of: document.firstBlock(ofItem: 1)), block = document.firstBlock(ofItem: 1) - 1
        let laid = document.laidBlock(block).block, end = view.surface.viewport.end(of: block)
        let copy = try #require(laid.controls.first { $0.action == "copy" }).rect
        #expect(end == next && Double(copy.minY - laid.height) == 2 && copy.minX == 716)
        // Off the top but for its buttons, it draws them still.
        view.surface.viewport.setOffset(end + 6, byReader: true)
        let drawn = view.surface.viewport.frame().blocks
        #expect(drawn.contains { $0.index == block })
        #expect(view.surface.viewport.control(at: CGPoint(x: 728, y: 10)) != nil)
    }

    /// Two prompts that stick together leave no line for them: they are beside the first one's bubble.
    @Test func whereTwoPromptsTouchTheyAreBeside() throws {
        let view = try Self.view([Self.prompt(place: .beside), Self.said("a")]), (bubble, last, top) = try Self.bubble(view)
        let line = last.controls.map { $0.rect.offsetBy(dx: 0, dy: top) }
        #expect(line.last?.maxX == bubble.minX - 8 && line.allSatisfy { $0.maxY == bubble.maxY - 5.375 })
    }

    /// A footer that shows nothing at rest has its buttons over the gap under it.
    @Test func aQuietFootersButtonsTakeNoRoom() throws {
        func turn(_ footer: Bool) throws -> TranscriptSurface {
            var item = TranscriptItem(id: "f", role: .assistant, kind: .tool,
                                      title: MacAgentPaneMarks.roomed(MacAgentPaneMarks.card + ["footer-rest", ""].joined(separator: MacAgentPaneMarks.field), 0, whole: true),
                                      text: [])
            item.offer = RowOffer([.init(id: "copy", icon: "action.copy", label: "Copy")], at: Self.now - 60_000, place: .under(0.5))
            var next = Self.prompt("ask2", "And the shed?", place: nil)
            next.title = MacAgentPaneMarks.roomed("", 32, whole: true)
            return try Self.view([Self.prompt(place: nil), Self.said("a")] + (footer ? [item] : []) + [next]).surface
        }
        let with = try turn(true), without = try turn(false), document = with.document
        let next = document.top(of: document.firstBlock(ofItem: 3)), bare = without.document.top(of: without.document.firstBlock(ofItem: 2))
        #expect(next == bare, "\(next), \(bare) without it")
        let block = document.firstBlock(ofItem: 2), laid = document.laidBlock(block).block, copy = try #require(laid.controls.first)
        #expect(laid.height == 0 && copy.rect == CGRect(x: 26, y: 0.5, width: 24, height: 28))
        let time = try #require(laid.glyphs.first)
        #expect(abs(CGFloat(time.x) - copy.rect.maxX - 8) < 1.2, "\(time.x)")
        // Pointing at the reply shows them, and they are pressed in the gap.
        let top = document.top(of: block)
        with.hover(at: CGPoint(x: 300, y: top - 5), now: 0)
        #expect(Self.rows(with, 1).map(\.blocks) == [block..<(block + 1)])
        #expect(with.viewport.control(at: CGPoint(x: 38, y: top + 14))?.block == block && with.viewport.item(at: CGPoint(x: 300, y: top + 14)) == 2)
    }

    /// A prompt's are there at once and go 200 ms after the pointer; a turn's fade in over 120 ms, and out over 80 after the same
    /// wait, which the pointer on another row ends (desktop.css `--cmux-hover-grace`).
    @Test func theyComeAndGoAsThePagesDo() throws {
        func ink(_ fades: Bool, _ moves: [(at: Double, on: Bool, elsewhere: Bool)], _ now: Double) -> Float {
            let place = HoverReveal.Place(id: "a", item: 0, count: 1, fades: fades)
            var reveal = HoverReveal()
            for move in moves where move.at <= now { reveal.point(on: move.on ? [place] : [], elsewhere: move.elsewhere, now: move.at) }
            return reveal.inks(now, cards: false) { _ in 0..<1 }.first?.ink ?? 0
        }
        let left = [(at: 0.0, on: true, elsewhere: true), (at: 1, on: false, elsewhere: false)]
        #expect([0, 1.19, 1.21].map { ink(false, left, $0) } == [1, 1, 0])
        #expect([0, 0.12, 1.2, 1.28].map { ink(true, left, $0) } == [0, 1, 1, 0])
        #expect(abs(ink(true, left, 0.06) - 0.685) < 0.01 && abs(ink(true, left, 1.24) - 0.315) < 0.01)
        // Onto another row, at once or during the wait; and back before it ended.
        #expect(ink(false, [left[0], (1, false, true)], 1.01) == 0)
        #expect(ink(true, left + [(1.1, false, true)], 1.18) < 0.001)
        #expect(ink(true, left + [(1.1, true, true)], 1.5) == 1)
    }
}
#endif
