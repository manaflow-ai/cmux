#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// Where a line's text stands in it, as measured in React's page (verify on 26550e7, K-a): its font's ascent and descent are
/// whole pixels and so is the room over them. Split evenly, prose stood 0.67 px lower and about half its lines drew a pixel low.
@MainActor @Suite("Page lines")
struct PageLineTests {
    static func blocks(_ text: String) throws -> [LaidBlock] {
        let document = try CodeCardDrawTests.view(width: 800, text: text).surface.document
        return (0..<document.blockCount).map { document.laidBlock($0).block }
    }

    @Test(arguments: [("Oak ash elm.", 16), ("## Oak ash", 18), ("### Oak ash", 17), ("- Oak ash", 16), ("> Oak ash", 16)] as [(String, CGFloat)])
    func aLinesTextStandsWhereThePagesDoes(text: String, down: CGFloat) throws {
        let line = try #require(try Self.blocks(text).first?.lines.first)
        #expect(line.origin.y - line.top == down)
    }

    @Test func everyLineOfAParagraphStandsAsFarDownItsOwn() throws {
        let lines = try #require(try Self.blocks(String(repeating: "oak ash elm ", count: 60)).first?.lines)
        #expect(lines.count > 3 && lines.allSatisfy { $0.origin.y - $0.top == 16 })
    }

    /// The page shapes a word of 24 characters or more a piece at a time, between the places it may end a line, and a shorter
    /// one whole (verify on 5df53f70, lv-brkp: Core Text kerned "_1" across them and put a piece too many on a line).
    @Test func aLongWordIsAsWideAsItsPieces() throws {
        let body = MacAgentPanePresenter().body
        func width(_ words: String) throws -> CGFloat {
            let line = try #require(try PageReplyTests.laid([.paragraph([PageSpan(words)])]).first?.lines.first)
            return CGFloat(CTLineGetTypographicBounds(line.line, nil, nil, nil))
        }
        func apart(_ pieces: [String]) -> CGFloat { pieces.reduce(0) { $0 + MacAgentPanePresenter.lineWidth($1, body) } }
        let long = ["abcdefghi_", "111111111_", "222222222_", "123456789"], short = ["abcdef_", "123456"]
        let word = try width(long.joined()), whole = try width(short.joined())
        #expect(abs(word - apart(long)) < 0.02, "\(word) of \(apart(long))")
        #expect(abs(whole - MacAgentPanePresenter.lineWidth(short.joined(), body)) < 0.02)
        #expect(apart(short) - whole > 1, "the font no longer kerns the pair")
    }

    /// A table's figures stay of one width in a word shaped so, in its first column's heavier font too.
    @Test func aLongWordInATableKeepsItsFigures() throws {
        let pieces = ["abcdefghi_", "111111111_", "222222222_", "123456789"], word = pieces.joined()
        let block = try PaneTableTests.table("| Bed |\n|---|\n| \(word) |\n", width: 800).block
        let line = try #require(block.lines.first { (block.text as NSString).substring(with: $0.range).contains(word) })
        let font = MacAgentPanePresenter.tabular(12.25, bold: true)
        let wide = pieces.reduce(0) { $0 + MacAgentPanePresenter.lineWidth($1, font) }
        #expect(abs(PaneTableTests.right(line) - line.origin.x - wide) < 0.02, "\(PaneTableTests.right(line) - line.origin.x) of \(wide)")
    }

    /// A prompt's bubble is as wide as its longest line on the page is, so that line stays one.
    @Test func aPromptOfOneLongWordStaysOnItsLine() throws {
        let word = "abcdefghi_" + Array(repeating: "123456789", count: 5).joined(separator: "_")
        let rich = try PageReplyTests.view([.paragraph([PageSpan(word)])], role: .user).surface.document
        #expect((0..<rich.blockCount).map { rich.laidBlock($0).block.lines.count } == [1])
    }

    @Test func inlineCodesFillAndALinksUnderlineStandWhereThePagesDo() throws {
        let block = try #require(try Self.blocks("Oak `ash` [elm](https://example.com/elm).").first), line = try #require(block.lines.first)
        let fill = try #require(block.rects.first { $0.color == MacColor.inlineCodeBackground.index }).rect
        #expect(abs(fill.minY - line.top - 3.25) < 0.001 && abs(fill.maxY - line.top - 19.75) < 0.001, "\(fill) in a line at \(line.top)")
        let under = try #require(block.rects.first { $0.color == MacColor.link.index }).rect
        #expect(under.minY == line.origin.y + 3 && under.height == 1)
    }

    /// A line of the page's own, opened or closed.
    static func line(_ id: String, _ label: String, kind: MacAgentPanePageRow.Kind = .line, open: Bool = false, runs: [String] = [], text: String = "",
                     _ change: (inout MacAgentPanePageRow) -> Void = { _ in }) -> TranscriptItem {
        var row = MacAgentPanePageRow(kind: kind)
        (row.label, row.icon, row.toggles, row.step) = (label, "tool.read", true, !runs.isEmpty)
        change(&row)
        return TranscriptItem(id: id, role: .assistant, kind: .tool, title: MacAgentPaneMarks.roomed(row.title, 0, runs: runs) + (open ? MacAgentPaneMarks.open : ""),
                              string: text)
    }

    static func view(_ items: [TranscriptItem]) throws -> MetalTranscriptNSView {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: 800, height: 400))
        view.surface.renderer.drawsIcons()
        view.setItems(items)
        for block in 0..<view.surface.document.blockCount { _ = view.surface.document.laidBlock(block) }
        return view
    }

    /// Down a turn, every line draws on the pixel row the page draws it on, however far the chat is scrolled: a prompt's bubble
    /// is 42.75 tall, so what follows starts between pixels, and the page rounds each line where it ends up. 768eb1fe put each
    /// block on a pixel of its own, and lines stood 0 or 1 px high by turns.
    @Test(arguments: [0, 10.4, 10.5, 33.25], [1.0, 2.0])
    func everyLineOfATurnDrawsOnThePagesRow(scrolled: Double, scale: Double) throws {
        // The page's baselines: the bubble's line, "Worked for", then five paragraphs 34.75 apart.
        let page: [Double] = [58, 127.75, 162.75, 197.5, 232.25, 267, 301.75]
        // Letters that end on the baseline, so a glyph's foot is its line's.
        let view = try Self.view([TranscriptItem(id: "u", role: .user, kind: .text, string: "Hill"), Self.line("w", "Hill", kind: .head),
                                  TranscriptItem(id: "a", role: .assistant, kind: .text, string: Array(repeating: "Hill", count: 5).joined(separator: "\n\n")),
                                  TranscriptItem(id: "u2", role: .user, kind: .text, string: String(repeating: "elm\n", count: 40))])
        let surface = view.surface
        surface.viewport.scale = scale
        surface.viewport.setOffset(scrolled, byReader: true)
        let visible = surface.viewport.frame().blocks.filter { surface.document.blocks[$0.index].item < 3 }
        surface.renderer.build(visible, document: surface.document, overlay: .init(), scale: Float(scale), width: 800)
        let feet = Set(surface.renderer.instances.filter { $0.kind & 0xFF == 0 }.map { Double($0.origin.y + $0.size.y) }).sorted()
        let start = (scrolled * scale + 0.5).rounded(.down)
        let rows = page.map { ($0 * scale - start + 0.5).rounded(.down) }
        // A glyph's quad runs a fixed part past its foot.
        let past = try #require(feet.first) - rows[0]
        #expect(feet.map { $0 - past } == rows && (0...2).contains(past), "\(feet) for \(rows)")
    }

    /// "Worked for" has its rule 33 down its row and its chevron on its line, and what it opens starts 40 down.
    @Test(arguments: [false, true])
    func aTurnsLineStandsInItsRowAsThePagesDoes(open: Bool) throws {
        let view = try Self.view([TranscriptItem(id: "u", role: .user, kind: .text, string: "Hill"), Self.line("w", "Hill", kind: .head, open: open),
                                  Self.line("r", "Read hill.txt")])
        // The row starts 32 under the bubble.
        let document = view.surface.document, head = document.laidBlock(1).block, top = document.top(of: 1) + 32
        #expect(top == 106.75)
        let rule = head.rects.first { $0.rect.height == 1 }.map { Double($0.rect.minY) }, chevron = head.icons.first.map { Double($0.rect.midY) }
        #expect(rule == 65.0 && chevron == 48.0, "\(rule ?? 0), \(chevron ?? 0)")
        let line = try #require(head.lines.first).origin.y
        #expect(Double(line) == 53.0)
        if open { #expect(document.top(of: 2) - top == 40.0) }
    }

    /// The page keeps 4 between a line and what it opens, but not under a step of an opened run (`.cv-tools > * + .cv-fold`):
    /// 768eb1fe drew a run's steps, and all under them, 4 px high, and a card a step opens 4 px low.
    @Test func whatALineOpensStandsAsFarUnderItAsOnThePage() throws {
        let shell = { (id: String, runs: [String]) in
            Self.line(id, "Counted", open: true, runs: runs, text: "4") { ($0.command, $0.wraps) = ("wc hill.txt", true) }
        }
        let document = try Self.view([Self.line("run", "Read a file", open: true), Self.line("step", "Read hill.txt", runs: ["run"]),
                                      shell("inner", ["run"]), shell("alone", [])]).surface.document
        let first = (0..<4).map { document.firstBlock(ofItem: $0) }
        let run = document.top(of: first[1]) - document.top(of: first[0]), step = document.top(of: first[2]) - document.top(of: first[1])
        // The first row stands 32 down the chat.
        #expect(run == 68.0 && step == 32.0, "\(run), \(step)")
        let card = { (item: Int) in document.laidBlock(first[item]).block.rects.first { $0.color == MacColor.cardRing.index }.map { Double($0.rect.minY) } }
        let inner = card(2), alone = card(3)
        #expect(inner == 36.0 && alone == 40.0, "\(inner ?? 0), \(alone ?? 0)")
    }

    /// How long a thought took stands at its row's end, and a long line is cut 8 short of it.
    @Test func aThoughtsTimeStandsAtItsRowsEnd() throws {
        func glyphs(_ took: String) throws -> [PlacedGlyph] {
            let view = try Self.view([Self.line("t", String(repeating: "oak ash elm ", count: 40)) { ($0.thought, $0.took) = (true, took) }])
            return view.surface.document.laidBlock(0).block.glyphs
        }
        let timed = try glyphs("12s"), plain = try glyphs(""), time = timed.suffix(3), words = timed.dropLast(3)
        #expect(Set(timed.map(\.y)) == [53])
        let start = try #require(time.first).x, end = try #require(words.last).x, last = try #require(time.last).x
        #expect(last > 770 && last < 784 && start > 755)
        // The chevron's room, then the time's.
        #expect(end < start - 8 - 16 && plain.count > words.count, "words end at \(end), the time starts at \(start)")
    }

    /// An opened thought reads on from its line as one text: whole, in the text's tone, 20 apart, a blank line where it has one.
    @Test func anOpenedThoughtReadsOnFromItsLine() throws {
        let long = String(repeating: "hill oak elm ", count: 20)
        func thought(_ label: String, gap: Bool = false, runs: [String] = []) throws -> (lines: [Double], tones: Set<ColorIndex>, end: Double) {
            let document = try Self.view([Self.line("t", label, open: true, runs: runs, text: "oak\nelm") { ($0.thought, $0.gap) = (true, gap) },
                                          Self.line("r", "Read hill.txt")]).surface.document
            let blocks = (0..<document.firstBlock(ofItem: 1)).map { (top: document.top(of: $0), block: document.laidBlock($0).block) }
            return (blocks.flatMap { at in at.block.lines.map { at.top + Double($0.origin.y) } }, Set(blocks.flatMap { $0.block.glyphs.map(\.color) }),
                    document.top(of: document.firstBlock(ofItem: 1)))
        }
        let short = try thought("hill"), first = try #require(short.lines.first)
        #expect(short.tones == [MacColor.text.index])
        // What follows starts where the last line ends: a line is 20 tall, and the first one's top is 38 down the chat.
        #expect(short.lines.map { $0 - first } == [0.0, 24.0, 44.0] && short.end - first == 64.0 - (first - 38.0), "\(short)")
        let parted = try thought("hill", gap: true).lines.map { $0 - first }, step = try thought("hill", runs: ["run"]).lines.map { $0 - first }
        #expect(parted == [0.0, 44.0, 64.0] && step == [0.0, 20.0, 40.0], "\(parted), \(step)")
        #expect(try thought(long).lines.count > 3)
    }
}
#endif
