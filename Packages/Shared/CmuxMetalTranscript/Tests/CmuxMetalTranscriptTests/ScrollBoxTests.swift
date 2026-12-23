#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// Long output and diffs in the pane's eight-row boxes, as the page shows them (`.cv-shell__body`,
/// `.cv-tool-output[data-output-viewport]`, `.cv-edit-diff__body`): 5f1bf72 drew every line, so an opened call pushed the
/// chat down by its whole output.
@MainActor @Suite("Scroll boxes")
struct ScrollBoxTests {
    enum Call: CaseIterable, Sendable {
        case shell, output, diff

        func item(lines: Int, status: TranscriptItem.Status = .completed) -> TranscriptItem {
            let open = MacAgentPaneMarks.open, field = MacAgentPaneMarks.field
            switch self {
            case .shell:
                return TranscriptItem(id: "call", role: .assistant, kind: .tool, title: "Run `seq 90`\(field)Ran seq\(open)", status: status,
                                      string: (1...lines).map { "shell line \($0)" }.joined(separator: "\n"))
            case .output:
                return TranscriptItem(id: "call", role: .assistant, kind: .tool, title: "Read notes.txt\(open)", status: status,
                                      string: (1...lines).map { "note \($0)" }.joined(separator: "\n"))
            case .diff:
                let head = "--- a/beds.txt\n+++ b/beds.txt\n@@ -1,0 +1,\(lines) @@\n"
                return TranscriptItem(id: "call", role: .assistant, kind: .diff, title: "Edit beds.txt\(open)", status: status,
                                      string: head + (1...lines).map { "+bed \($0)" }.joined(separator: "\n"))
            }
        }
    }

    static let prose = String(repeating: "A line of prose around the call, long enough to fill the column and wrap onto a second line of it.\n\n",
                              count: 20)

    /// The call between two long replies, its row 100 under the view's top.
    static func view(_ item: TranscriptItem) throws -> MetalTranscriptNSView {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: 800, height: 600))
        view.setItems([TranscriptItem(id: "a", role: .assistant, kind: .text, string: prose), item,
                       TranscriptItem(id: "b", role: .assistant, kind: .text, string: prose)])
        let surface = view.surface
        for block in 0..<surface.document.blockCount { _ = surface.document.laidBlock(block) }
        surface.viewport.setOffset(surface.document.top(of: surface.document.firstBlock(ofItem: 1)) - 100, byReader: true)
        _ = surface.viewport.frame()
        return view
    }

    static func callHeight(_ view: MetalTranscriptNSView) -> Double {
        let document = view.surface.document
        return document.top(of: document.firstBlock(ofItem: 2)) - document.top(of: document.firstBlock(ofItem: 1))
    }

    /// The call's lines that show, by their words, and the frame's box.
    static func shown(_ view: MetalTranscriptNSView) -> (lines: [String], band: PageHeights.Band?) {
        let document = view.surface.document
        let blocks = view.surface.viewport.frame().blocks.filter { document.blocks[$0.index].item == 1 && !$0.bands.isEmpty }
        var lines: [String] = []
        for block in blocks {
            guard let line = block.block.lines.first,
                  let rect = block.shown(CGRect(x: 0, y: CGFloat(block.y) + line.top, width: 10, height: line.bottom - line.top)),
                  rect.height > 1, !lines.contains(block.block.text) else { continue }
            lines.append(block.block.text)
        }
        return (lines, box(blocks))
    }

    /// The box around `blocks`' lines: what stands over and under them in their first and last block has a band of its own.
    static func box(_ blocks: [TranscriptViewport.VisibleBlock]) -> PageHeights.Band? {
        blocks.compactMap(\.bands.first).max { $0.bottom - $0.top < $1.bottom - $1.top }
    }

    /// The middle of the box on screen.
    static func middle(_ view: MetalTranscriptNSView) throws -> CGPoint {
        let band = try #require(shown(view).band)
        return CGPoint(x: 400, y: (band.top + band.bottom) / 2)
    }

    /// Eight lines show whole; from the ninth on the call is as tall as it was, however many follow.
    @Test(arguments: Call.allCases)
    func aLongCallIsEightRowsTall(call: Call) throws {
        let eight = try Self.view(call.item(lines: 8)), nine = try Self.view(call.item(lines: 9)), many = try Self.view(call.item(lines: 90))
        #expect(Self.shown(eight).band == nil && Self.shown(many).band != nil)
        #expect(Self.callHeight(many) == Self.callHeight(nine) && Self.callHeight(many) <= Self.callHeight(eight))
        let band = try #require(Self.shown(many).band)
        #expect(band.bottom - band.top == 144 && band.fadeTop == 0 && band.fadeBottom == 28)
    }

    /// A wheel over the box scrolls its lines and not the chat, to the last one, where the fade goes. There a new swipe
    /// goes on to the chat, but from a Shell card's box, which keeps it (`overscroll-behavior: contain`).
    @Test(arguments: Call.allCases)
    func aWheelScrollsTheBoxAndThenTheChat(call: Call) throws {
        let view = try Self.view(call.item(lines: 90)), viewport = view.surface.viewport, start = viewport.offset
        let point = try Self.middle(view), first = Self.shown(view).lines
        view.wheel(by: CGVector(dx: 0, dy: -36), at: point, begins: true)
        let after = Self.shown(view)
        #expect(viewport.offset == start && after.lines != first && after.lines.contains(first[3]), "\(after.lines)")
        // One gesture stays in the box it began in, its momentum too.
        view.wheel(by: CGVector(dx: 0, dy: -100_000), at: point, begins: false)
        view.wheel(by: CGVector(dx: 0, dy: -50), at: point, begins: false)
        let end = Self.shown(view)
        #expect(viewport.offset == start && end.band?.fadeBottom == 0, "\(end.lines)")
        #expect(end.lines.last?.hasSuffix(" 90") == true && end.lines.count == 8, "\(end.lines)")
        view.wheel(by: CGVector(dx: 0, dy: -50), at: point, begins: true)
        #expect(viewport.offset == (call == .shell ? start : start + 50))
        // Beside the card the chat scrolls.
        let before = viewport.offset
        view.wheel(by: CGVector(dx: 0, dy: 20), at: CGPoint(x: 4, y: point.y), begins: true)
        #expect(viewport.offset == before - 20)
    }

    /// Nothing of the lines draws past the box, and the card keeps its corners under it.
    @Test(arguments: Call.allCases, [1.0, 2.0])
    func theLinesStayInTheBox(call: Call, scale: Double) throws {
        let view = try Self.view(call.item(lines: 90)), surface = view.surface
        surface.viewport.scale = scale
        surface.scrollBox("call", by: 31)
        let visible = surface.viewport.frame().blocks, band = try #require(Self.shown(view).band)
        surface.renderer.build(visible, document: surface.document, overlay: .init(), scale: Float(scale), width: 800)
        let quads = surface.renderer.instances.filter { $0.kind >> 8 > 0 }
        let texts = quads.filter { $0.kind & 0xFF == 0 }.map { surface.renderer.bands[Int($0.kind >> 8)].inner }
        #expect(!texts.isEmpty)
        for edges in texts where edges.w > 0 {
            #expect(edges.x == Float((band.top - band.over) * scale).rounded() && edges.y == Float(band.bottom * scale).rounded())
            #expect(edges.w == 28 * Float(scale))
        }
        // The card's own slices are cut at the box, not faded, and run on under it.
        let cards = quads.filter { $0.kind & 0xFF == 2 }.map { surface.renderer.bands[Int($0.kind >> 8)].inner }
        #expect(cards.contains { $0.y == Float(band.bottom * scale).rounded() && $0.w == 0 })
        #expect(cards.contains { $0.x == Float(band.bottom * scale).rounded() })
    }

    /// Lines the box hides are still the call's: select-all copies every one, and a drag held past the box's end reaches
    /// the last.
    @Test func selectionReachesTheHiddenLines() throws {
        let view = try Self.view(Call.shell.item(lines: 90)), surface = view.surface
        surface.selectAll()
        #expect(surface.selectedText?.contains("shell line 89\nshell line 90") == true)
        let band = try #require(Self.shown(view).band)
        surface.beginSelection(at: CGPoint(x: 42, y: band.top + 9), granularity: .character, extending: false)
        let past = CGPoint(x: 700, y: band.bottom + 30), start = surface.viewport.offset
        for _ in 0..<600 { surface.autoscroll(pointer: past, frameSeconds: 1.0 / 60) }
        #expect(surface.selectedText?.contains("shell line 1\n") == true && surface.selectedText?.contains("shell line 90") == true)
        #expect(surface.viewport.offset == start)
    }

    /// A running command's box shows its newest lines as they come, until the reader scrolls up in it.
    @Test func aRunningCommandShowsItsNewestLines() throws {
        let view = try Self.view(Call.shell.item(lines: 30, status: .running))
        #expect(Self.shown(view).lines.last == "shell line 30")
        view.replaceItem(at: 1, with: Call.shell.item(lines: 34, status: .running))
        #expect(Self.shown(view).lines.last == "shell line 34")
        view.wheel(by: CGVector(dx: 0, dy: 90), at: try Self.middle(view), begins: true)
        let read = Self.shown(view).lines
        view.replaceItem(at: 1, with: Call.shell.item(lines: 40, status: .running))
        #expect(Self.shown(view).lines == read)
        view.replaceItem(at: 1, with: Call.shell.item(lines: 41))
        #expect(Self.shown(view).lines == read)
    }

    /// `count` lines as wide as a Shell card's text column takes, to the character.
    static func full(_ count: Int, extra: Int = 0) -> TranscriptItem {
        let presenter = MacAgentPanePresenter()
        let room = MacAgentPanePresenter.outputFrame(shell: true, wraps: true, boxed: false, col: presenter.column(800)).room
        let line = String(repeating: "x", count: Int(room / presenter.codeAdvance) + extra)
        var item = Call.shell.item(lines: 1)
        item.text = Array(Array(repeating: line, count: count).joined(separator: "\n").utf8)
        return item
    }

    /// Output taller than its box gives 8 px of its width to the scrollbar, so a line that just fitted wraps; and it is the
    /// rows that count, not the lines.
    @Test func aBoxedOutputWrapsShortOfItsScrollbar() throws {
        func rows(_ view: MetalTranscriptNSView) -> [Int] {
            let document = view.surface.document
            return (0..<document.blockCount).filter { document.blocks[$0].kind == .toolLine }.map { document.laidBlock($0).block.lines.count }
        }
        let eight = try Self.view(Self.full(8)), nine = try Self.view(Self.full(9))
        #expect(rows(eight) == Array(repeating: 1, count: 8) && Self.shown(eight).band == nil)
        #expect(rows(nine) == Array(repeating: 2, count: 9) && Self.shown(nine).band != nil)
        let four = try Self.view(Self.full(4, extra: 1)), five = try Self.view(Self.full(5, extra: 1))
        #expect(rows(four) == Array(repeating: 2, count: 4) && Self.shown(four).band == nil)
        #expect(Self.shown(five).band != nil && Self.callHeight(five) == Self.callHeight(nine))
    }

    /// A box's thumb shows while it scrolls, as far down as its lines are, and is gone a second after.
    @Test(arguments: [Call.shell, .output])
    func theThumbComesAndGoesWithTheScroll(call: Call) throws {
        let view = try Self.view(call.item(lines: 90)), viewport = view.surface.viewport
        var now = 100.0
        viewport.sideways.clock = { now }
        func thumbs() -> [TranscriptViewport.VisibleBlock.BoxThumb] { viewport.frame().blocks.flatMap(\.thumbs) }
        #expect(thumbs().isEmpty)
        let point = try Self.middle(view), band = try #require(Self.shown(view).band)
        view.wheel(by: CGVector(dx: 0, dy: -300), at: point, begins: true)
        now += 0.3
        let first = try #require(thumbs().first)
        #expect(thumbs().count == 1 && first.ink == 1 && first.rect.width == 4)
        // The card's right edge is 16 in; a Shell card's box ends 12 before it.
        let edge: CGFloat = call == .shell ? 800 - 16 - 14 : 800 - 16 - 2
        #expect(first.rect.maxX == edge)
        view.wheel(by: CGVector(dx: 0, dy: -100_000), at: point, begins: false)
        now += 0.3
        let last = try #require(thumbs().first)
        #expect(last.rect.minY > first.rect.minY && last.rect.height == first.rect.height)
        #expect(abs(last.rect.maxY - (band.bottom + (call == .shell ? 0 : 8) - 2)) < 0.001, "\(last.rect) in \(band)")
        now += 2
        #expect(thumbs().isEmpty && !viewport.sideways.isMoving)
    }

    /// Under the end of a longer output is Show all, the card's whole bottom row (`.cv-output-more`), 32 tall; a Shell card's takes in
    /// its 12 of padding. The box over it is any output's.
    @Test(arguments: [Call.shell, .output])
    func aCutOutputsCardEndsInShowAll(call: Call) throws {
        var item = call.item(lines: 90)
        let plain = try Self.view(item)
        item.fold = RichFold(more: "Show all output", less: "Show less", open: false, cut: true)
        let view = try Self.view(item), document = view.surface.document, last = document.itemRange(ofItem: 1).upperBound - 1
        let band = try #require(Self.shown(view).band)
        #expect(band.bottom - band.top == 144 && band.fadeBottom == 28)
        #expect(Self.callHeight(view) - Self.callHeight(plain) == (call == .shell ? 20 : 32))
        let row = try #require(document.laidBlock(last).block.controls.first)
        #expect(row.action == "unfold" && row.label == "Show all output" && row.rect.height == 32 && row.rect.width == 754)
        // It is pressed where it shows, under the box, though the last line is far down in it.
        let pressed = view.surface.viewport.control(at: CGPoint(x: 700, y: band.bottom + 20))
        #expect(pressed == TranscriptControlRef(block: last, index: 0))
        item.fold = RichFold(more: "Show all output", less: "Show less", open: true, cut: true)
        #expect(try Self.view(item).surface.document.laidBlock(last).block.controls.map(\.label) == ["Show less"])
    }

    /// A shell's box parts the "…" over a long output's end from its lines by 8 (`.cv-shell__body` `gap`); any other output's "…" is a
    /// line of its text. Shown whole, neither has it.
    @Test(arguments: [Call.shell, .output])
    func aCutOutputsLinesStandUnderItsMark(call: Call) throws {
        var item = call.item(lines: 1)
        item.text = Array("\u{2026}\nbed 201\nbed 202".utf8)
        func pitches(open: Bool) throws -> [Double] {
            item.fold = RichFold(more: "Show all output", less: "Show less", open: open, cut: true)
            let document = try Self.view(item).surface.document
            let lines = document.itemRange(ofItem: 1).filter { document.blocks[$0].kind == .toolLine }
            #expect(lines.count == 3)
            return zip(lines, lines.dropFirst()).map { document.top(of: $1) - document.top(of: $0) }
        }
        #expect(try pitches(open: false) == (call == .shell ? [26, 18] : [18, 18]))
        #expect(try pitches(open: true) == [18, 18])
    }

    /// A thought is prose, not output: opened, it shows whole.
    @Test func anOpenedThoughtShowsWhole() throws {
        var row = MacAgentPanePageRow(kind: .line)
        (row.label, row.icon, row.toggles, row.thought) = ("Thought about the beds", "tool.thought", true, true)
        let thought = TranscriptItem(id: "call", role: .assistant, kind: .tool, title: row.title + MacAgentPaneMarks.open,
                                     string: (1...30).map { "bed \($0)" }.joined(separator: "\n"))
        let view = try Self.view(thought)
        #expect(Self.shown(view).band == nil && Self.callHeight(view) > 30 * 20)
    }
}
#endif
