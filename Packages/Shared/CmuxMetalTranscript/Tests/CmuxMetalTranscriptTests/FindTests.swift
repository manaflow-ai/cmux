#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// Find in Chat over the Metal transcript: the pane's page picks the match and opens what hides it, the transcript marks what it
/// draws and goes there. Before, Metal only showed no match at all.
@MainActor @Suite("Find")
struct FindTests {
    typealias Quad = (rect: CGRect, color: SIMD4<Float>)

    static let colors = TranscriptFind.Colors(match: RGBA(hex: 0xF5C542, alpha: 0.4), current: RGBA(hex: 0xF5C542), ink: RGBA(hex: 0x1D1D1F))

    static func find(_ words: String, in item: String? = nil, to last: String? = nil, nth: Int = 0, step: String = "1") -> TranscriptFind {
        TranscriptFind(words: words, current: item.map { .init(first: $0, last: last ?? $0, nth: nth) }, step: step, colors: colors)
    }

    static func text(_ id: String, _ words: String, role: TranscriptItem.Role = .assistant) -> TranscriptItem {
        TranscriptItem(id: id, role: role, kind: .text, string: words)
    }

    static func view(_ items: [TranscriptItem], dark: Bool = false) throws -> MetalTranscriptNSView {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        view.setFrameSize(NSSize(width: 800, height: 600))
        view.setItems(items)
        return view
    }

    /// Draws a frame: what it marks, in order, and its letters.
    static func draw(_ view: MetalTranscriptNSView, at now: Double = 100) -> (marks: [Quad], letters: [Quad]) {
        let surface = view.surface, renderer = surface.renderer
        surface.showMatch(now: now)
        var overlay = TranscriptRenderer.Overlay()
        overlay.finder = surface.finder
        renderer.build(surface.viewport.frame().blocks, document: surface.document, overlay: overlay, scale: 1, width: 800)
        func place(_ quad: QuadInstance) -> Quad {
            (rect: CGRect(x: CGFloat(quad.origin.x), y: CGFloat(quad.origin.y), width: CGFloat(quad.size.x), height: CGFloat(quad.size.y)), color: quad.color)
        }
        // Marks are opaque but for a hair, as the page writes them.
        return (renderer.instances.filter { $0.kind & 0xFF == 2 && $0.color.w == 0.99 }.map(place), renderer.instances.filter { $0.kind & 0xFF == 0 }.map(place))
    }

    static func near(_ color: SIMD4<Float>, _ hex: UInt32) -> Bool {
        let want = RGBA(hex: hex)
        return abs(color.x - want.r) < 1.5 / 255 && abs(color.y - want.g) < 1.5 / 255 && abs(color.z - want.b) < 1.5 / 255
    }

    static func offset(_ view: MetalTranscriptNSView) -> Double { view.surface.viewport.offset }

    static let filler = String(repeating: "Rake the beds before the frost comes, and water them after it.\n\n", count: 60)

    // MARK: What is marked

    /// Each match has a fill behind its letters, as tall as their font; the current one is stronger and draws its own letters. The
    /// colours are what the page's own code makes of the theme's on each surface (`fitHighlightOn`, run on the page's palette).
    @Test(arguments: [
        (false, 0xF0DEAA, 0xB68D00, 0x1D1D1F, 0xD1BF8B, 0x997600, 0x000000),
        (true, 0x74612C, 0xF5C542, 0x1D1D1F, 0x877440, 0xF5C542, 0x1D1D1F),
    ] as [(Bool, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32)])
    func aMatchIsFitToWhatItStandsOn(dark: Bool, page: UInt32, current: UInt32, ink: UInt32, bubble: UInt32, currentOnBubble: UInt32, inkOnBubble: UInt32) throws {
        let view = try Self.view([Self.text("u", "Where does the oak go?", role: .user), Self.text("a", "The Oak goes north, one more oak south.")], dark: dark)
        view.setFind(Self.find("oak", in: "a", nth: 1))
        var drawn = Self.draw(view)
        #expect(drawn.marks.count == 3 && Self.near(drawn.marks[0].color, bubble) && Self.near(drawn.marks[1].color, page) && Self.near(drawn.marks[2].color, current),
                "\(drawn.marks)")
        // 14 px text: 14 over the baseline and 3 under it, in a line of 22.75.
        #expect(drawn.marks.allSatisfy { $0.rect.height == 17 } && drawn.marks.allSatisfy { $0.rect.width > 18 && $0.rect.width < 30 }, "\(drawn.marks)")
        let mark = drawn.marks[2].rect
        #expect(drawn.letters.filter { mark.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) }.count == 3)
        #expect(drawn.letters.allSatisfy { mark.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) == (Self.near($0.color, ink) && $0.color.w == 0.99) })
        view.setFind(Self.find("oak", in: "u", step: "2"))
        drawn = Self.draw(view)
        #expect(Self.near(drawn.marks[0].color, currentOnBubble) && Self.near(drawn.marks[2].color, page), "\(drawn.marks)")
        #expect(drawn.letters.filter { $0.color.w == 0.99 }.allSatisfy { Self.near($0.color, inkOnBubble) })
        view.setFind(nil)
        #expect(Self.draw(view).marks.isEmpty)
    }

    /// Inline code and a fence are surfaces of their own.
    @Test func codeIsASurfaceOfItsOwn() throws {
        let view = try Self.view([Self.text("a", "Plant `oak` here.\n\n```\nlet oak = 1\n```\n")])
        view.setFind(Self.find("oak"))
        let marks = Self.draw(view).marks
        #expect(marks.count == 2 && Self.near(marks[0].color, 0xDECC98) && Self.near(marks[1].color, 0xE7D5A1), "\(marks)")
    }

    /// Letters match whatever their case, a match at a time, and across a line's end each line has its part.
    @Test func matchesAreFoundAsThePageFindsThem() throws {
        let view = try Self.view([Self.text("a", "OAKOAK \u{130}stanbul " + String(repeating: "winter barley oats rye ", count: 40))]), finder = view.surface.finder
        for (words, count) in [("oakoak", 1), ("oak", 2), ("aKo", 1), ("istanbul", 1), ("\u{130}stan", 1), ("oax", 0), ("", 0)] {
            view.setFind(Self.find(words))
            #expect(finder.ranges(in: 0).count == count, "\(words)")
        }
        view.setFind(Self.find("winter barley oats rye"))
        let marks = Self.draw(view).marks, lines = Set(marks.map(\.rect.minY)).count
        #expect(finder.ranges(in: 0).count == 40 && marks.count > 40 && marks.count <= 40 + lines - 1, "\(marks.count) parts on \(lines) lines")
        #expect(marks.allSatisfy { $0.rect.minX >= 30 && $0.rect.maxX <= 784 })
    }

    /// A row's words are a summary, which the page leaves out (`data-find-skip`) unless it says which part it reads; what the row
    /// opens to is read, and so is a search's list, as far as it shows.
    @Test func aRowsOwnWordsAreMarkedOnlyWhereThePageReadsThem() throws {
        var named = PageLineTests.line("named", "Read oak.md")
        named.searched = 5..<11
        let hits = #"[{"b":"hits","icon":"file","t":"oak.md","path":"/garden/oak.md","opens":true,"lines":[{"n":3,"t":"oak"},{"n":4,"t":"the oak"}]}]"#
        let found = try FoundRowTests.item(hits, label: "2 oak matches", fold: RichFold(more: "Show all", less: "Show less", open: false, cut: true, rows: 2))
        let view = try Self.view([PageLineTests.line("plain", "Read oak.md"), named, PageLineTests.line("call", "Ran oak", open: true, text: "one oak\ntwo"), found])
        view.setFind(Self.find("oak"))
        let document = view.surface.document, finder = view.surface.finder
        let counts = document.items.indices.map { item in document.itemRange(ofItem: item).reduce(0) { $0 + finder.ranges(in: $1).count } }
        #expect(counts == [0, 1, 1, 2])
    }

    // MARK: Going there

    /// A new match goes a third of the way down the view and the view stays; one that is whole in view moves nothing. Then the
    /// reader's own scroll is theirs.
    @Test func theViewGoesToTheMatch() throws {
        let view = try Self.view([Self.text("a", Self.filler + "The oak is here, and the oak again.\n\n" + Self.filler)]), viewport = view.surface.viewport
        #expect(viewport.followsBottom)
        view.setFind(Self.find("oak", in: "a"))
        let mark = try #require(Self.draw(view).marks.first?.rect)
        #expect(abs(mark.minY - 200) <= 1 && !viewport.followsBottom, "\(mark)")
        let there = Self.offset(view)
        view.setFind(Self.find("oak", in: "a", nth: 1, step: "2"))
        #expect(Self.draw(view, at: 100.1).marks.count == 2 && Self.offset(view) == there)
        viewport.scroll(by: 900)
        _ = Self.draw(view, at: 100.2)
        #expect(Self.offset(view) == there + 900)
        view.appendTextAndDraw(" More.")
        #expect(Self.offset(view) == there + 900)
        // The same match again, asked for anew.
        view.setFind(Self.find("oak", in: "a", nth: 1, step: "3"))
        #expect(Self.draw(view, at: 101).marks.count == 2)
    }

    /// What holds the match opens a moment after the step to it: the match is still brought into view, and stays there while rows
    /// over it grow, for a while. After that the rows are the reader's.
    @Test func theMatchStaysInViewWhileItsRowsOpen() throws {
        let view = try Self.view([Self.text("a", Self.filler), PageLineTests.line("call", "Ran a check"), Self.text("b", Self.filler)]), viewport = view.surface.viewport
        viewport.setOffset(0, byReader: false)
        viewport.followsBottom = false
        view.setFind(Self.find("oak"))
        _ = Self.draw(view)
        #expect(Self.offset(view) == 0)
        view.splice(1..<2, with: [PageLineTests.line("call", "Ran a check", open: true, text: "one\noak\nthree")])
        view.setFind(Self.find("oak", in: "call"))
        let mark = try #require(Self.draw(view, at: 103).marks.first?.rect)
        #expect(abs(mark.minY - 200) <= 1, "\(mark)")
        // Rows come over it in the same moment.
        view.splice(0..<1, with: [Self.text("z", Self.filler), Self.text("a", Self.filler)])
        #expect(Self.draw(view, at: 103.1).marks.first.map { $0.rect.minY >= 0 && $0.rect.maxY <= 600 } == true)
        let settled = Self.offset(view)
        view.surface.viewport.setOffset(0, byReader: false)
        _ = Self.draw(view, at: 110)
        #expect(Self.offset(view) == 0 && settled > 0)
    }

    /// In a long output the box scrolls to the match first.
    @Test func aBoxScrollsToItsMatch() throws {
        let lines = (1...90).map { $0 == 70 ? "the oak" : "line \($0)" }.joined(separator: "\n")
        let view = try Self.view([Self.text("a", Self.filler), PageLineTests.line("call", "Ran a check", open: true, text: lines), Self.text("b", Self.filler)])
        view.setFind(Self.find("oak", in: "call"))
        let mark = try #require(Self.draw(view).marks.first?.rect)
        let box = try #require(view.surface.document.heights.box("call")), top = box.top - Self.offset(view), bottom = box.bottom - Self.offset(view)
        #expect(box.offset > 0 && Double(mark.minY) > top && Double(mark.maxY) < bottom, "\(mark) in \(top)...\(bottom)")
        #expect(abs(Double(mark.minY) - 200) <= 1)
    }

    /// A page finds more than draws (a link's address): the current match is then the last one drawn, and one in an item that is not
    /// there yet is none.
    @Test func theCurrentMatchIsOneThatDraws() throws {
        let view = try Self.view([Self.text("a", "oak ash oak"), Self.text("b", "elm"), Self.text("c", "oak")]), finder = view.surface.finder
        view.setFind(Self.find("oak", in: "a", nth: 5))
        #expect(finder.match?.block == 0 && finder.match?.range == 8..<11)
        view.setFind(Self.find("oak", in: "a", to: "c", nth: 2))
        #expect(finder.match?.block == 2)
        view.setFind(Self.find("oak", in: "b"))
        #expect(finder.match == nil)
        view.setFind(Self.find("oak", in: "gone"))
        #expect(finder.match == nil)
    }
}

private extension MetalTranscriptNSView {
    func appendTextAndDraw(_ words: String) {
        appendText(Array(words.utf8))
        _ = FindTests.draw(self, at: 100.3)
    }
}
#endif
