#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// Replies drawn from the page's own parsed Markdown (``PageReply``) stand where React's page put them, as measured on 26550e7
/// (verify K1 to K5 and K-a to K-e). The column is 30 to 784 in a view 800 wide.
@MainActor @Suite("Page replies")
struct PageReplyTests {
    static func view(_ blocks: [PageBlock], width: CGFloat = 800, role: TranscriptItem.Role = .assistant) throws -> MetalTranscriptNSView {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: width, height: 600))
        view.setItems([TranscriptItem(id: "a", role: role, kind: .text, rich: PageReply(blocks).rich)])
        return view
    }

    static func laid(_ blocks: [PageBlock], width: CGFloat = 800) throws -> [LaidBlock] {
        let document = try view(blocks, width: width).surface.document
        return (0..<document.blockCount).map { document.laidBlock($0).block }
    }

    /// Where each thing stands: a line of words by its text, a code card as "card", a table as "table".
    struct Places {
        var by: [String: CGRect] = [:]
        @MainActor init(_ blocks: [PageBlock]) throws {
            let document = try PageReplyTests.view(blocks).surface.document
            for index in 0..<document.blockCount { _ = document.laidBlock(index) }
            var cards = 0
            for index in 0..<document.blockCount {
                let laid = document.laidBlock(index).block, top = CGFloat(document.top(of: index)), text = laid.text as NSString
                for line in laid.lines where document.blocks[index].kind != .codeLine {
                    let words = InlineRoom.words(text.substring(with: line.range)).trimmingCharacters(in: .whitespacesAndNewlines)
                    by[words] = CGRect(x: line.origin.x - 30, y: top + line.top, width: 0, height: line.bottom - line.top)
                }
                if document.blocks[index].kind == .table, let box = laid.rects.first(where: { $0.color == TranscriptPalette.clear }) {
                    by["table"] = box.rect.offsetBy(dx: -30, dy: top)
                }
                guard let ring = laid.rects.first(where: { $0.color == MacColor.cardRing.index }) else { continue }
                if document.blocks[index].flags.contains(.firstInGroup) { cards += 1 }
                let slice = ring.rect.offsetBy(dx: -30, dy: top), name = "card \(cards)"
                by[name] = by[name].map { $0.union(slice) } ?? slice
            }
        }

        /// The room between `above`'s foot and `below`'s top.
        func gap(_ above: String, _ below: String) throws -> CGFloat {
            let a = try #require(by[above], "no \(above)"), b = try #require(by[below], "no \(below) in \(by.keys.sorted())")
            return b.minY - a.maxY
        }

        func left(_ name: String) throws -> CGFloat { try #require(by[name], "no \(name)").minX }
    }

    static func code(_ text: String, _ lang: String = "python", label: String? = "Python") -> PageBlock {
        .code(PageCode(lang: lang, code: text, open: nil, label: label, wrap: false, panel: nil, as: nil))
    }

    static let table = PageTable(align: nil, head: ["Bed", "Water"], rows: [["South", "daily"], ["North", "weekly"]])

    // MARK: Nesting (K5)

    @Test func whatIsInAListItemStandsInItAsThePagesDoes() throws {
        let places = try Places([.paragraph("Beds:"), .list(first: 1, items: [
            PageListItem("One", children: [Self.code("water()")]), PageListItem("Two", children: [.table(Self.table)]),
            PageListItem("Three", children: [.paragraph("More on three")]), PageListItem("Four", children: [.quote([.paragraph("Said of four")])]),
            PageListItem("Five"),
        ])])
        #expect(try places.gap("Beds:", "One") == 12 && places.left("One") == 28)
        #expect(try places.gap("One", "card 1") == 0 && places.left("card 1") == 28 && places.by["card 1"]?.maxX == 754)
        #expect(try places.gap("card 1", "Two") == 31)
        #expect(try places.gap("Two", "table") == 6.5 && places.gap("table", "Three") == 26)
        // Centred in the item.
        let table = try #require(places.by["table"])
        #expect(abs((table.minX - 28) - (754 - table.maxX)) < 0.1)
        #expect(try places.gap("Three", "More on three") == 0 && places.left("More on three") == 28 && places.gap("More on three", "Four") == 24)
        #expect(try places.gap("Four", "Said of four") == 0 && places.left("Said of four") == 49 && places.gap("Said of four", "Five") == 33.5)
    }

    @Test func whatIsInAQuoteStandsInItAsThePagesDoes() throws {
        let places = try Places([.list(first: nil, items: [PageListItem("Before")]), .quote([
            .paragraph("Quoted"), .list(first: nil, items: [PageListItem("Its list")]), Self.code("water()"),
        ]), .paragraph("Between"), .quote([.paragraph("Outer"), .quote([.paragraph("Inner")]), .paragraph("Outer again")]), .paragraph("That is all.")])
        #expect(try places.gap("Before", "Quoted") == 12 && places.left("Quoted") == 21)
        #expect(try places.gap("Quoted", "Its list") == 3.5 && places.left("Its list") == 49)
        #expect(try places.gap("Its list", "card 1") == 6.5 && places.left("card 1") == 21 && places.gap("card 1", "Between") == 12)
        #expect(try places.gap("Outer", "Inner") == 0 && places.left("Inner") == 42)
        #expect(try places.gap("Inner", "Outer again") == 21.5 && places.gap("Outer again", "That is all.") == 12)
    }

    /// A quote's bar runs its whole height, whatever is in it, and an inner one its own.
    @Test func aQuotesBarRunsFromItsTopToItsFoot() throws {
        let document = try Self.view([.quote([.paragraph("Outer"), .quote([.paragraph("Inner")]), .paragraph("Outer again")])]).surface.document
        var outer: [CGRect] = [], inner: [CGRect] = []
        for index in 0..<document.blockCount {
            for bar in document.laidBlock(index).block.rects where bar.color == MacColor.strongRule.index {
                let rect = bar.rect.offsetBy(dx: 0, dy: CGFloat(document.top(of: index)))
                if rect.minX == 30 { outer.append(rect) } else { inner.append(rect) }
            }
        }
        #expect(outer.count == 3 && inner.count == 1 && inner[0].minX == 51)
        #expect(zip(outer, outer.dropFirst()).allSatisfy { abs($0.maxY - $1.minY) < 0.001 }, "\(outer)")
        let whole: CGFloat = 3 * 22.75 + 21.5, run = outer.reduce(0) { $0 + $1.height }
        #expect(run == whole && inner[0].height == 22.75, "\(run)")
    }

    // MARK: Lines (K-a)

    @Test(arguments: [("p", 22.75, 23.75, 16), ("h2", 24, 26, 18), ("h3", 22, 24, 17)] as [(String, CGFloat, CGFloat, CGFloat)])
    func aLineWithCodeIsAsTallAsThePages(kind: String, plain: CGFloat, coded: CGFloat, down: CGFloat) throws {
        func height(_ words: PageWords) throws -> CGFloat {
            let block: PageBlock = kind == "p" ? .paragraph(words) : .heading(kind == "h2" ? 2 : 3, words)
            let line = try #require(try Self.laid([block]).first?.lines.first)
            #expect(line.origin.y - line.top == down)
            return line.bottom - line.top
        }
        #expect(try height("Oak ash elm") == plain)
        #expect(try height(["Oak ", PageSpan("ash", f: 8), " elm"]) == coded)
    }

    @Test func onlyTheLineWithCodeIsTaller() throws {
        let laid = try #require(try Self.laid([.paragraph(["First line\nand ", PageSpan("code", f: 8), " here\nand the last"])]).first)
        let top = try #require(laid.lines.first?.top)
        #expect(laid.lines.map { $0.origin.y - top } == [16, 38.75, 62.5] && laid.lines.last.map { $0.bottom - top } == 69.25)
    }

    /// Code at a line's start keeps its padding before its letters, and one a line cuts has none at the cut (K-b).
    @Test func codesPaddingGoesWithItsLetters() throws {
        let laid = try #require(try Self.laid([.paragraph([PageSpan("ash", f: 8), " is a tree"])]).first)
        let fill = try #require(laid.rects.first { $0.color == MacColor.inlineCodeBackground.index })
        #expect(fill.rect.minX == 30 && fill.corners == 15 && laid.glyphs.first?.x == 35)
        let cut = try #require(try Self.laid([.paragraph([PageSpan(String(repeating: "oak ash ", count: 30) + "elm", f: 8)])]).first)
        let fills = cut.rects.filter { $0.color == MacColor.inlineCodeBackground.index }
        #expect(fills.count == cut.lines.count && fills.count > 1)
        #expect(fills.first?.corners == 9 && fills.last?.corners == 6 && fills.dropFirst().allSatisfy { $0.rect.minX == 30 })
    }

    // MARK: Chips (K1, K-e)

    static func path(_ label: String) -> PageSpan { PageSpan(label, chip: "path", icon: "file.markdown", press: "path::/garden/" + label) }

    @Test func aPathsChipIsItsIconAndNameOverDots() throws {
        let laid = try #require(try Self.laid([.paragraph(["See ", Self.path("notes.md"), " for more"])]).first)
        let line = try #require(laid.lines.first), icon = try #require(laid.icons.first)
        #expect(icon.name == MacAgentPaneMarks.icon("file.markdown") && abs(icon.rect.width - 12.6) < 0.001 && icon.color == MacColor.link.index)
        // Drawn once: a3dbea9 drew each twice, which made it look bold.
        #expect(laid.icons.count == 1)
        #expect(abs(icon.rect.maxY - line.origin.y - 1.68) < 0.001)
        let dots = laid.rects.filter { $0.color == MacColor.dots.index && $0.rect.width == 1 }
        let start = try #require(dots.first).rect.minX
        #expect(abs(start - icon.rect.maxX - 3) < 0.001 && dots.allSatisfy { $0.rect.minY == line.origin.y + 3 })
        let control = try #require(laid.controls.first)
        #expect(control.action == "press:path::/garden/notes.md" && control.label == "notes.md" && laid.links.isEmpty)
        #expect(abs(control.rect.minX - icon.rect.minX) < 0.001)
    }

    /// A chip is one box: it goes whole to the next line, even from right after a bracket.
    @Test func aChipGoesWholeToTheNextLine() throws {
        let name = "a-name-long-enough-to-need-a-line.md"
        for fill in 1..<60 {
            let laid = try #require(try Self.laid([.paragraph([PageSpan(String(repeating: "oak ", count: fill) + "("), Self.path(name), ") and on"])]).first)
            let label = (laid.text as NSString).range(of: name)
            #expect(laid.lines.contains { NSLocationInRange(label.location, $0.range) && NSMaxRange(label) < NSMaxRange($0.range) }, "\(fill)")
            #expect(laid.controls.first?.others.isEmpty == true)
        }
    }

    /// One wider than the column has lines of its own, its words wrapped under its icon, and the text after it starts another.
    @Test func aChipWiderThanTheColumnHasLinesOfItsOwn() throws {
        let name = Array(repeating: "a-chip-label-that-has-to-wrap", count: 6).joined(separator: "-") + ".md"
        let laid = try #require(try Self.laid([.paragraph(["Long chip: ", Self.path(name), " and after it."])]).first)
        let words = laid.lines.map { InlineRoom.words((laid.text as NSString).substring(with: $0.range)) }
        #expect(words.first == "Long chip: " && words.last?.trimmingCharacters(in: .whitespaces) == "and after it." && words.count > 3, "\(words)")
        #expect(laid.controls.first?.rects.count == words.count - 2)
    }

    @Test func aLinksLineIsFullUnderThePointer() throws {
        let laid = try #require(try Self.laid([.paragraph(["See ", PageSpan("the beds", href: "https://example.com/beds", chip: "web")])]).first)
        #expect(laid.links == ["https://example.com/beds"] && laid.controls.isEmpty)
        let lines = laid.rects.filter { $0.rect.height == 1 }
        #expect(lines.map(\.color) == [MacColor.linkLine.index, MacColor.link.index])
        #expect(lines.map { $0.isDrawn(pointing: []) } == [true, false] && lines.map { $0.isDrawn(pointing: [.link(0)]) } == [false, true])
    }

    // MARK: Tasks, struck words, notes (K2 to K4)

    @Test func aTasksBoxStandsBesideItsWords() throws {
        let laid = try Self.laid([.list(first: nil, items: [
            PageListItem("Beds", children: [.list(first: nil, items: [PageListItem("Weed", task: true), PageListItem("Water", task: false)])]),
        ])])
        #expect(laid.count == 3)
        let done = laid[1], open = laid[2], tick = try #require(done.icons.first)
        #expect(done.lines.first?.origin.x == 80 && tick.name == GlyphAtlas.tick)
        let box = try #require(open.rects.first { $0.color == MacColor.taskFill.index }), top = try #require(open.lines.first?.top)
        #expect(box.rect.minX == 58.5 && abs(box.rect.minY - top - 4.8) < 0.001 && box.rect.width == 14 && box.strokeColor == MacColor.taskLine.index)
        #expect(open.icons.isEmpty)
    }

    @Test func aStruckWordsLineIsOverItsMiddle() throws {
        let laid = try #require(try Self.laid([.paragraph([PageSpan("struck", f: 4), " and ", PageSpan("code()", f: 12)])]).first)
        let baseline = try #require(laid.lines.first?.origin.y), lines = laid.rects.filter { $0.rect.height == 1 }
        #expect(lines.map { $0.rect.minY - baseline } == [-5, -3])
        // Over the code's letters, not its padding.
        let fill = try #require(laid.rects.first { $0.color == MacColor.inlineCodeBackground.index })
        #expect(abs(lines[1].rect.minX - fill.rect.minX - 5) < 0.01 && abs(fill.rect.maxX - lines[1].rect.maxX - 5) < 0.01)
    }

    @Test func notesStandUnderTheirLine() throws {
        let laid = try Self.laid([.paragraph(["Beans", PageSpan("1", chip: "note"), " and peas."]),
                                  .notes([PageNote(n: 1, i: "Broad ones."), PageNote(n: 2, i: "Early ones.")])])
        #expect(laid.count == 3)
        let number = try #require(laid[0].controls.first), line = try #require(laid[0].lines.first)
        #expect(number.action == "press:note:1" && line.bottom - line.top == 22.75)
        let raised = try #require(laid[0].glyphs.first { $0.color == MacColor.noteInk.index })
        #expect(abs(line.origin.y - CGFloat(raised.y) - 5.667) < 0.01)
        let rule = try #require(laid[1].rects.first { $0.color == MacColor.notesRule.index }), first = try #require(laid[1].lines.first)
        #expect(rule.rect.minY == 12 && rule.rect.minX == 30 && rule.rect.width == 754 && first.top == 23 && first.origin.x == 50)
        #expect(first.bottom - first.top == 19 && laid[2].lines.first?.top == 4)
    }

    /// A click on a footnote's number rides to its note, just into view, and the reader's own scroll ends the ride.
    @Test func aNotesNumberRidesToItsNote() throws {
        let long = Array(repeating: "Beans climb whatever stands near them.", count: 60).joined(separator: "\n")
        let view = try Self.view([.paragraph(["Beans", PageSpan("2", chip: "note"), "."]), .paragraph(PageWords([PageSpan(long)])),
                                  .notes([PageNote(n: 1, i: "Broad ones."), PageNote(n: 2, i: "Early ones.")]), .paragraph(PageWords([PageSpan(long)]))])
        let viewport = view.surface.viewport, document = view.surface.document
        for index in 0..<document.blockCount { _ = document.laidBlock(index) }
        viewport.setOffset(0, byReader: true)
        let now = ProcessInfo.processInfo.systemUptime
        viewport.reveal(note: "2", inItem: "a", still: false, now: now)
        #expect(viewport.isJumping && viewport.offset == 0)
        viewport.ride(now: now + 0.1)
        let half = viewport.offset
        viewport.ride(now: now + 1)
        let note = try #require((0..<document.blockCount).first { document.laidBlock($0).block.text.hasPrefix("Early ones") })
        let foot = document.top(of: note) + document.heights.height(note)
        #expect(!viewport.isJumping && half > 0 && half < viewport.offset && abs(viewport.offset + viewport.height - foot) < 0.01)
        // It shows now: nothing moves.
        viewport.reveal(note: "2", inItem: "a", still: false)
        #expect(!viewport.isJumping)
        viewport.setOffset(0, byReader: true)
        viewport.reveal(note: "2", inItem: "a", still: false)
        viewport.scroll(by: 10)
        #expect(!viewport.isJumping && viewport.offset == 10)
    }

    // MARK: Copy and streaming

    @Test func aCopyHasTheWordsAndNoRoom() throws {
        let view = try Self.view([.paragraph(["See ", Self.path("notes.md"), " and ", PageSpan("code", f: 8), "."])])
        view.surface.selectAll()
        let copied = try #require(view.surface.selectedText)
        #expect(copied.contains("See notes.md and code.") && !copied.contains(InlineRoom.character), "\(copied)")
    }

    /// However a reply grows, it looks as one drawn whole: every block's place, height and words.
    @Test func aReplyThatGrowsLooksAsOneDrawnWhole() throws {
        let view = try Self.view([.paragraph("Beds")]), document = view.surface.document
        var reply = PageReply([.paragraph("Beds")])
        func check(_ step: Int) throws {
            let whole = try Self.view(reply.blocks).surface.document
            #expect(document.blockCount == whole.blockCount, "step \(step)")
            for index in 0..<min(document.blockCount, whole.blockCount) {
                let grown = document.laidBlock(index).block, fresh = whole.laidBlock(index).block
                #expect(grown.height == fresh.height && grown.text == fresh.text && document.blocks[index].flags == whole.blocks[index].flags, "step \(step), block \(index)")
            }
            #expect(document.totalHeight == whole.totalHeight, "step \(step)")
        }
        func put(_ range: Range<Int>, _ blocks: [PageBlock]) {
            let change = reply.replace(range, with: blocks)
            view.replaceLeaves(ofItem: 0, change.range, with: change.text)
        }
        let edits: [(Range<Int>, [PageBlock])] = [
            (0..<1, [.paragraph("Beds and paths")]), (1..<1, [.list(first: 1, items: [PageListItem("South")])]),
            (1..<2, [.list(first: 1, items: [PageListItem("South", children: [.quote([.paragraph("damp")])]), PageListItem("North")])]),
            (2..<2, [.table(Self.table)]), (3..<3, [.paragraph("So:")]), (0..<1, [.paragraph(["Beds and ", Self.path("paths.md")])]),
            (4..<4, [.code(PageCode(lang: "python", code: "water(", open: true, label: "Python", wrap: nil, panel: nil, as: nil))]),
        ]
        for (step, edit) in edits.enumerated() {
            put(edit.0, edit.1)
            try check(step)
        }
        for (step, add) in ["south)\nw", "ait()\n", "\n", "water(north)"].enumerated() {
            let added = reply.addCode(add), change = try #require(added)
            view.replaceLeaves(ofItem: 0, change.range, with: change.text)
            try check(10 + step)
        }
        put(4..<5, [Self.code("water(south)\nwait()\n\nwater(north)"), .paragraph("Done.")])
        try check(20)
        put(1..<4, [])
        try check(21)
    }
}
#endif
