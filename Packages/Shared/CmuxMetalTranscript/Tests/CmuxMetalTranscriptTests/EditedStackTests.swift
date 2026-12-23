#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// An opened edited-files card as the page shows it (EditedFilesCard.css `.acpmux-edited-stack`, stackEdge.ts, stackWheel.ts):
/// its files are one stack that scrolls, each file's name held at the stack's top. 3c70c130 drew every file at full height.
@MainActor @Suite("Edited files' stack")
struct EditedStackTests {
    static func words(_ mark: String, _ name: String, flags: String) -> String {
        mark + [name, "+30", "", flags, "", name, "-", ""].joined(separator: MacAgentPaneMarks.field)
    }

    /// File `index` of the card: `lines` added lines, or its name alone (`folded`).
    static func file(_ index: Int, of count: Int, lines: Int, folded: Bool = false) -> TranscriptItem {
        let flags = "c" + (index > 0 ? "l" : "") + (index < count - 1 ? "j" : "") + (folded ? "f" : "")
        let title = MacAgentPaneMarks.roomed(words(MacAgentPaneMarks.file, "bed-\(index).txt", flags: flags), 0, runs: ["card"])
        let head = "--- a/bed-\(index).txt\n+++ b/bed-\(index).txt\n@@ -0,0 +1,\(lines) @@\n"
        return TranscriptItem(id: "file-\(index)", role: .assistant, kind: .diff, title: title + (folded ? "" : MacAgentPaneMarks.open),
                              string: head + (1...lines).map { "+row \($0) of bed \(index)" }.joined(separator: "\n"))
    }

    /// The card under a long reply and over another, in a view 600 tall whose page is `page`.
    static func view(files: Int = 3, lines: Int = 30, page: CGFloat = 700) throws -> MetalTranscriptNSView {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: 800, height: 600))
        view.surface.viewport.setPageHeight(page)
        let prose = String(repeating: "A line of prose about the garden, long enough to fill the column and wrap onto a second line.\n\n", count: 20)
        let head = TranscriptItem(id: "card", role: .assistant, kind: .diff,
                                  title: words(MacAgentPaneMarks.edit, "Edited \(files) files", flags: "j") + MacAgentPaneMarks.open, string: "")
        view.setItems([TranscriptItem(id: "a", role: .assistant, kind: .text, string: prose), head]
            + (0..<files).map { file($0, of: files, lines: lines) } + [TranscriptItem(id: "b", role: .assistant, kind: .text, string: prose)])
        let document = view.surface.document
        for block in 0..<document.blockCount { _ = document.laidBlock(block) }
        place(view, 20)
        return view
    }

    static func top(_ view: MetalTranscriptNSView, _ item: Int) -> Double {
        view.surface.document.top(of: view.surface.document.firstBlock(ofItem: item)) - view.surface.viewport.offset
    }

    /// Puts the card's head `y` under the view's top.
    static func place(_ view: MetalTranscriptNSView, _ y: Double) {
        view.surface.viewport.setOffset(top(view, 1) + view.surface.viewport.offset - y, byReader: true)
    }

    /// How tall item `item` is in the stack, shown or not.
    static func height(_ view: MetalTranscriptNSView, _ item: Int) -> Double {
        let document = view.surface.document
        return document.itemRange(ofItem: item).reduce(0) { $0 + document.heights.height($1) }
    }

    static func box(_ view: MetalTranscriptNSView) throws -> PageHeights.Hit { try #require(view.surface.document.heights.box("card")) }

    /// How far the stack is scrolled; nil: it shows whole.
    static func scrolled(_ view: MetalTranscriptNSView) -> Double? { view.surface.document.heights.box("card")?.offset }

    /// What the stack shows, from the top down: a file's name or its line, and where it does.
    static func shown(_ view: MetalTranscriptNSView) -> [(words: String, top: Double, bottom: Double)] {
        let document = view.surface.document
        return view.surface.viewport.frame().blocks.compactMap { block in
            guard !block.bands.isEmpty, !block.block.text.isEmpty else { return nil }
            let (top, bottom) = block.shown(block.y, block.y + Double(block.block.height))
            let name = document.blocks[block.index].kind == .toolHeader
            return bottom - top < 0.5 ? nil : (name ? "= " + block.block.text : block.block.text, top, bottom)
        }
    }

    /// A card with no counts to say (its files' old text was never read) has its title 9 lower, in the head's middle.
    @Test func aCardWithNoCountsHasItsTitleInTheHeadsMiddle() throws {
        func line(_ counts: String) throws -> Double {
            let words = [counts.isEmpty ? "Edited 1 file" : "Edited beds.txt", counts, "", "", "", "", "-", ""].joined(separator: MacAgentPaneMarks.field)
            let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
            view.setFrameSize(NSSize(width: 800, height: 300))
            view.setItems([TranscriptItem(id: "card", role: .assistant, kind: .diff, title: MacAgentPaneMarks.edit + words, string: "")])
            return Double(try #require(view.surface.document.laidBlock(0).block.lines.first).origin.y)
        }
        let plain = try line(""), counted = try line("+30")
        #expect(plain - counted == 9.0)
    }

    /// The stack is 60% of the page tall however many files are in it, and as tall as its files while they fit.
    @Test func theStackIsAPartOfThePage() throws {
        let three = try Self.view(), one = try Self.view(files: 1, lines: 8), ten = try Self.view(files: 10)
        let card = { (view: MetalTranscriptNSView, files: Int) in Self.top(view, 2 + files) - Self.top(view, 1) }
        #expect(card(ten, 10) == card(three, 3))
        #expect(try Self.box(three).bottom - Self.box(three).top == 420)
        #expect(one.surface.document.heights.box("card") == nil && card(one, 1) < card(three, 3))
        three.surface.viewport.setPageHeight(500)
        #expect(try Self.box(three).bottom - Self.box(three).top == 300)
    }

    /// A file's name stays at the stack's top while its lines pass under it, which go clear there and never show through it,
    /// until the next file pushes it out.
    @Test func aFilesNameStaysOverItsLines() throws {
        let view = try Self.view(), top = try Self.box(view).top - view.surface.viewport.offset
        #expect(Self.shown(view).first?.words == "= bed-0.txt")
        view.surface.scrollBox("card", by: 100)
        let held = Self.shown(view)
        #expect(held[0].words == "= bed-0.txt" && held[0].top == top && held[0].bottom == top + 32)
        #expect(held[1].words.hasSuffix("of bed 0") && held[1].top == top + 32, "\(held.prefix(3))")
        #expect(zip(held, held.dropFirst()).allSatisfy { $0.bottom <= $1.top + 0.001 })
        let fades = view.surface.viewport.frame().blocks.filter { !$0.bands.isEmpty }.map { $0.bands.first?.fadeTop }
        #expect(fades.first == 0 && fades.dropFirst().first == 12)
        // The next file's name is 20 under the top: the first's has 20 left.
        view.surface.scrollBox("card", by: Self.height(view, 2) - 120)
        let pushed = Self.shown(view)
        #expect(pushed[0].words == "= bed-0.txt" && pushed[0].bottom == top + 20)
        #expect(pushed[1].words == "= bed-1.txt" && pushed[1].top == top + 20, "\(pushed.prefix(3))")
        view.surface.scrollBox("card", by: 60)
        #expect(Self.shown(view).first?.words == "= bed-1.txt")
    }

    /// A swipe over the files first brings the whole card into view, then scrolls them, then goes on to the chat, all in one
    /// gesture; a wheel's notch moves one of them.
    @Test func aSwipeGoesFromTheChatToTheFilesAndBack() throws {
        let view = try Self.view(), viewport = view.surface.viewport
        // The card is 484 tall, 200 down with the 16 over it: 84 of it lie under the view's foot, and 8 are kept clear there.
        Self.place(view, 184)
        let start = viewport.offset, point = CGPoint(x: 400, y: 400)
        view.wheel(by: CGVector(dx: 0, dy: -50), at: point, begins: true)
        #expect(viewport.offset == start + 50 && Self.scrolled(view) == 0)
        view.wheel(by: CGVector(dx: 0, dy: -100), at: point, begins: false)
        #expect(viewport.offset == start + 92 && Self.scrolled(view) == 58)
        let reach = try Self.box(view).reach
        view.wheel(by: CGVector(dx: 0, dy: -(reach - 58 + 30)), at: point, begins: false)
        #expect(viewport.offset == start + 122 && Self.scrolled(view) == reach)
        // Its momentum stays with the chat, wherever the pointer is by now.
        view.wheel(by: CGVector(dx: 0, dy: -300), at: point, begins: false)
        #expect(viewport.offset == start + 422)
        Self.place(view, 184)
        let again = viewport.offset
        view.wheel(by: CGVector(dx: 0, dy: 16), at: point, begins: true, notch: true)
        #expect(viewport.offset == again && Self.scrolled(view) == reach - 16)
        view.wheel(by: CGVector(dx: 0, dy: -16), at: point, begins: true, notch: true)
        #expect(viewport.offset == again + 16 && Self.scrolled(view) == reach - 16)
    }

    /// The held name still folds its file, and stays where it was pressed.
    @Test func theHeldNameFoldsItsFileInPlace() throws {
        let view = try Self.view(), top = try Self.box(view).top - view.surface.viewport.offset, offset = view.surface.viewport.offset
        view.surface.scrollBox("card", by: Self.height(view, 2) + 90)
        #expect(Self.shown(view).first?.words == "= bed-1.txt")
        let control = try #require(view.surface.viewport.control(at: CGPoint(x: 60, y: top + 16)))
        let (item, found) = try #require(view.surface.document.control(control))
        #expect(item == "file-1" && found.action == "toggle-file")
        view.keepingItem(item) { view.replaceItem(at: 3, with: Self.file(1, of: 3, lines: 30, folded: true)) }
        let after = Self.shown(view)
        #expect(after[0].words == "= bed-1.txt" && after[0].top == top && after[1].words == "= bed-2.txt", "\(after.prefix(3))")
        #expect(view.surface.viewport.offset == offset)
    }

    /// While more files lie past the stack's foot, what shows there is cut to the card's round corners and the card's ring
    /// runs around them; at the stack's end its last line closes the card as in any card.
    @Test(arguments: [1.0, 2.0])
    func theCardKeepsItsFoot(scale: Double) throws {
        let view = try Self.view(), surface = view.surface
        surface.viewport.scale = scale
        // The last line, which closes the card, begins to show.
        surface.scrollBox("card", by: try Self.box(view).reach - 4)
        func quads() -> [QuadInstance] {
            surface.renderer.build(surface.viewport.frame().blocks, document: surface.document, overlay: .init(), scale: Float(scale), width: 800)
            return surface.renderer.instances.filter { $0.kind >> 8 > 0 }
        }
        let box = try Self.box(view), foot = Float((box.bottom - surface.viewport.offset) * scale).rounded()
        let cut = quads()
        let cards = cut.map { surface.renderer.bands[Int($0.kind >> 8)].card }.filter { $0.z > 0 }
        #expect(!cards.isEmpty && cards.allSatisfy { $0 == SIMD4(Float(30 * scale), Float(784 * scale), Float(10 * scale), foot) }, "\(cards.first ?? .zero)")
        let ring = cut.filter { $0.stroke > 0 && $0.color == .zero }
        #expect(ring.count == 1 && ring[0].origin.y + ring[0].size.y == foot)
        #expect(!cut.contains { $0.kind & 0xFF == 2 && $0.corners == 12 && $0.stroke == 0 })
        surface.scrollBox("card", by: 100_000)
        let ended = quads()
        #expect(ended.allSatisfy { surface.renderer.bands[Int($0.kind >> 8)].card == .zero && $0.stroke == 0 })
        #expect(ended.contains { $0.corners == 12 && $0.origin.y + $0.size.y == foot })
    }

    /// Select-all copies the lines the stack hides too.
    @Test func selectionReachesTheHiddenFiles() throws {
        let view = try Self.view()
        view.surface.selectAll()
        #expect(view.surface.selectedText?.contains("row 30 of bed 2") == true)
    }
}
#endif
