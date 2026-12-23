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

    static func find(_ words: String, in item: String? = nil, to last: String? = nil, nth: Int = 0, step: String = "1",
                     colors: TranscriptFind.Colors = FindTests.colors) -> TranscriptFind {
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
        renderer.atlas.reset(scale: 1)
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

    /// Where what item `index` shows begins in the view.
    static func head(_ view: MetalTranscriptNSView, _ index: Int) -> Double { view.surface.document.head(ofItem: index) - offset(view) }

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

    /// The app's own theme in every font a chat has, against what React's page drew (a build's pages, measured): a match is as tall
    /// as its letters' font, whatever its line's height, and keeps its colour over the page while a bubble, inline code and an output
    /// each move it.
    @Test(arguments: [
        (false, [0x9CC3EA, 0x86AED5, 0x8FB7DE, 0xA8D0F8], [0x0869CB, 0x0869CB, 0x0869CB, 0x0869CB]),
        (true, [0x153C63, 0x2B5279, 0x20476E, 0x1B4169], [0x0869CB, 0x3488ED, 0x2279DC, 0x146FD2]),
    ] as [(Bool, [UInt32], [UInt32])])
    func matchesAreAsThePageDrewThem(dark: Bool, others: [UInt32], currents: [UInt32]) throws {
        let blue = RGBA(hex: 0x0869CB), colors = TranscriptFind.Colors(match: RGBA(blue.r, blue.g, blue.b, 0.4), current: blue, ink: RGBA(hex: 0xFFFFFF))
        let words = "The maple, the **maple** and `maple`.\n\n## Maple care\n\n| Maple | When |\n| --- | --- |\n| rake | fall |\n"
        let view = try Self.view([Self.text("u", "Where does the maple go?", role: .user), Self.text("a", words),
                                  PageLineTests.line("call", "Ran a check", open: true, text: "one maple row")], dark: dark)
        view.setFind(Self.find("maple", colors: colors))
        let marks = Self.draw(view).marks
        let heights: [CGFloat] = [17, 17, 17, 15, 21, 15, 14]
        #expect(marks.map(\.rect.height) == heights, "\(marks.map(\.rect))")
        let surfaces = [1, 0, 0, 2, 0, 0, 3]
        for (mark, surface) in zip(marks, surfaces) { #expect(Self.near(mark.color, others[surface]), "\(mark) on \(surface)") }
        // The reader on each in turn: the mark is stronger, the page's dark bubble and inline code take black letters on it.
        for (nth, (item, of)) in [("u", 0), ("a", 0), ("a", 2), ("call", 0)].enumerated() {
            view.setFind(Self.find("maple", in: item, nth: of, step: "s\(nth)", colors: colors))
            let surface = [1, 0, 2, 3][nth], drawn = Self.draw(view, at: 200 + Double(nth))
            let black = dark && (surface == 1 || surface == 2)
            #expect(drawn.marks.filter { Self.near($0.color, currents[surface]) }.count == 1, "\(item) \(of): \(drawn.marks.map(\.color))")
            let own = drawn.letters.filter { $0.color.w == 0.99 }
            #expect(own.count == 5 && own.allSatisfy { Self.near($0.color, black ? 0x000000 : 0xFFFFFF) }, "\(item) \(of): \(own.map(\.color))")
        }
    }

    /// A link's words on the page are marked as the words beside them, whose colour theirs is not; its underline, the row right under the
    /// fill, is in the letters' own colour as far as the match goes. Against what React's page drew.
    @Test(arguments: [(false, 0x9CC3EA, 0x0869CB), (true, 0x153C63, 0x0869CB)] as [(Bool, UInt32, UInt32)])
    func aLinksMatchKeepsItsUnderline(dark: Bool, other: UInt32, current: UInt32) throws {
        let blue = RGBA(hex: 0x0869CB), colors = TranscriptFind.Colors(match: RGBA(blue.r, blue.g, blue.b, 0.4), current: blue, ink: RGBA(hex: 0xFFFFFF))
        let view = try Self.view([Self.text("a", "The maple, the [maple walk](https://example.com/walk).")], dark: dark), palette = MacAgentPanePresenter().palette(dark: dark)
        func lines(_ mark: Quad) -> [Quad] {
            view.surface.renderer.instances.filter { $0.kind & 0xFF == 2 && $0.color.w == 1 && $0.size.y == 1 }
                .map { (rect: CGRect(x: CGFloat($0.origin.x), y: CGFloat($0.origin.y), width: CGFloat($0.size.x), height: CGFloat($0.size.y)), color: $0.color) }
                .filter { $0.rect.minX >= mark.rect.minX && $0.rect.maxX <= mark.rect.maxX && $0.rect.minY >= mark.rect.minY && $0.rect.minY <= mark.rect.maxY }
        }
        view.setFind(Self.find("maple", in: "a", colors: colors))
        var marks = Self.draw(view).marks
        #expect(marks.count == 2 && Self.near(marks[0].color, current) && Self.near(marks[1].color, other), "\(marks)")
        #expect(marks[0].rect.height == marks[1].rect.height && lines(marks[0]).isEmpty)
        let link = palette[MacColor.link.index], line = try #require(lines(marks[1]).first)
        #expect(line.rect.width == marks[1].rect.width && line.rect.minY == marks[1].rect.maxY, "\(line) in \(marks[1])")
        #expect(line.color == SIMD4(link.r, link.g, link.b, 1))
        view.setFind(Self.find("maple", in: "a", nth: 1, step: "2", colors: colors))
        marks = Self.draw(view, at: 101).marks
        let own = try #require(lines(marks[1]).first)
        #expect(Self.near(marks[1].color, current) && Self.near(own.color, 0xFFFFFF), "\(own)")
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

    /// A match far down its row goes a third of the way down the view and the view stays there for the next one on the line. Then
    /// the reader's own scroll is theirs.
    @Test func theViewGoesToTheMatch() throws {
        let view = try Self.view([Self.text("a", Self.filler + "The oak is here, and the oak again.\n\n" + Self.filler)]), viewport = view.surface.viewport
        #expect(viewport.followsBottom)
        view.setFind(Self.find("oak", in: "a"))
        let mark = try #require(Self.draw(view).marks.first?.rect)
        // A third of the way down, under the room the page keeps over a chat's first row (React: 340 of 924).
        #expect(abs(mark.minY - 232) <= 1 && !viewport.followsBottom, "\(mark)")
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

    /// The page puts the row that holds the match a third of the way down its whole height, its composer's included, not the match
    /// itself, under the room it keeps over a chat's first row (React: 340 of 924). A row that is not whole in view moves even with
    /// its match in sight, as opening Find does in a long reply; one that is whole in view stays.
    @Test func theViewGoesToTheMatchsRow() throws {
        let view = try Self.view([Self.text("a", Self.filler), Self.text("b", "The oak is here.\n\n" + Self.filler),
                                  Self.text("c", "One oak, then an oak."), Self.text("d", Self.filler)]), viewport = view.surface.viewport
        viewport.setPageHeight(750)
        view.setFind(Self.find("oak", in: "b"))
        let mark = try #require(Self.draw(view).marks.first?.rect), third = 282.0, down = Double(mark.minY) - third
        #expect(abs(Self.head(view, 1) - third) <= 1, "\(Self.head(view, 1))")
        #expect(down > 0 && down < 5, "\(mark)")
        viewport.scroll(by: 150)
        view.setFind(Self.find("oak", in: "b", step: "2"))
        _ = Self.draw(view, at: 101)
        #expect(abs(Self.head(view, 1) - third) <= 1, "\(Self.head(view, 1))")
        view.setFind(Self.find("oak", in: "c", step: "3"))
        _ = Self.draw(view, at: 102)
        #expect(abs(Self.head(view, 2) - third) <= 1, "\(Self.head(view, 2))")
        viewport.scroll(by: -120)
        let there = Self.offset(view)
        view.setFind(Self.find("oak", in: "c", nth: 1, step: "4"))
        _ = Self.draw(view, at: 103)
        #expect(Self.offset(view) == there)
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
        #expect(abs(Self.head(view, 1) - 232) <= 1, "\(Self.head(view, 1))")
        #expect(mark.minY > 232 && mark.maxY <= 600, "\(mark)")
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
        // The box took the match into view: the view itself went to the row.
        #expect(abs(Self.head(view, 1) - 232) <= 1, "\(Self.head(view, 1))")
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
