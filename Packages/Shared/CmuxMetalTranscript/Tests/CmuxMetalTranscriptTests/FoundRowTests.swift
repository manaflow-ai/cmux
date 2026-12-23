#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// What a file search found is listed as React's card lists it (FileResultCard.css `.cv-filematches`): the counts, then each file
/// and its lines. Before, the app drew the search's raw output.
@MainActor @Suite("What a search found")
struct FoundRowTests {
    /// A search's row under its call's line, 2 under it.
    static func item(_ md: String, label: String = "4 matches · 2 files", fold: RichFold? = nil) throws -> TranscriptItem {
        var page = MacAgentPanePageRow(kind: .found)
        page.label = label
        let reply = try JSONDecoder().decode(PageReply.self, from: Data(md.utf8))
        var item = TranscriptItem(id: "found", role: .assistant, kind: .tool, title: MacAgentPaneMarks.roomed(page.title, 2) + MacAgentPaneMarks.open, rich: reply.rich)
        item.fold = fold
        return item
    }

    static func view(_ item: TranscriptItem) throws -> MetalTranscriptNSView {
        try PageLineTests.view([PageLineTests.line("line", "Searched for oak", open: true), item, PageLineTests.line("next", "Read")])
    }

    /// Its rows, by their tops from the row's own.
    static func rows(_ view: MetalTranscriptNSView) -> [(top: CGFloat, block: LaidBlock)] {
        let rows = ToolDetailTests.blocks(view, item: 1), top = rows.first?.top ?? 0
        return rows.map { (top: $0.top - top, block: $0.laid) }
    }

    /// The room it takes, to the next row.
    static func height(_ view: MetalTranscriptNSView) throws -> CGFloat {
        try #require(ToolDetailTests.blocks(view, item: 2).first).top - #require(ToolDetailTests.blocks(view, item: 1).first).top
    }

    static let two = #"[{"b":"hits","icon":"file","t":"beds/north.md","path":"/garden/beds/north.md","opens":true,"lines":[{"n":3,"t":"\toak,  by the gate"},{"n":1204,"t":"oak"}]},{"b":"hits","icon":"file","t":"gone.txt","path":"/garden/gone.txt","count":7,"lines":[]}]"#

    @Test func aFileStandsOverItsLines() throws {
        let view = try Self.view(try Self.item(Self.two)), rows = Self.rows(view)
        #expect(rows.map(\.block.text) == ["4 matches · 2 files", "beds/north.md", "oak, by the gate", "oak", "gone.txt"])
        // 2 under the line, the counts 14 tall; 2 over each file, 24 tall; a line 20; 8 under the last.
        #expect(rows.map(\.top) == [0, 16, 42, 62, 82])
        #expect(try Self.height(view) == 116)
        let first = rows[1].block, icon = try #require(first.icons.first)
        #expect(icon.name == MacAgentPaneMarks.icon("file") && icon.rect == CGRect(x: 30, y: 6, width: 16, height: 16) && first.lines.first?.origin.x == 54)
        // A number ends where the icon does, and moves its line on when it is wider.
        #expect(rows[2].block.lines.first?.origin.x == 54 && (rows[3].block.lines.first?.origin.x ?? 0) > 54)
        #expect(rows[4].block.glyphs.contains { $0.color == MacColor.muted.index })
        // A file's name stands 17 under its row's top, as its count does, and a line's words 14 (verify react-search-cards.md, rsc-list).
        let below = rows.dropFirst().map { row in (row.block.lines.first?.origin.y ?? 0) - (row.block.height - (row.block.text.contains(".") ? 24 : 20)) }
        #expect(Array(below.prefix(3)) == [17, 14, 14])
        #expect(rows[4].block.glyphs.allSatisfy { $0.y == 2 + 17 })
    }

    /// Only a file the host has opens, at the line pressed.
    @Test func aFileThatOpensIsAButton() throws {
        let rows = Self.rows(try Self.view(try Self.item(Self.two)))
        #expect(rows.map { $0.block.controls.map(\.action) } == [[], ["block:0:open"], ["block:0:open:0"], ["block:0:open:1"], []])
        #expect(rows[1].block.controls.first?.rect == CGRect(x: 30, y: 2, width: 754, height: 24) && rows[2].block.controls.first?.label == "/garden/beds/north.md:3")
        // The rest of its path comes up on it, and its fill's corners are a control's.
        #expect(rows[2].block.controls.first?.tip == "/garden/beds/north.md:3" && rows[1].block.controls.first?.radius == 9)
    }

    /// A line longer than the column is cut to it, however long it is.
    @Test func aLongLineIsCut() throws {
        let line = String(repeating: "oak and elm ", count: 20_000)
        let rows = Self.rows(try Self.view(try Self.item(#"[{"b":"hits","icon":"file","t":"min.js","path":"/min.js","count":12,"lines":[{"n":1,"t":"\#(line)"}]}]"#)))
        let cut = try #require(rows.last).block
        let end = try #require(cut.lines.first.map { $0.origin.x + CTLineGetTypographicBounds($0.line, nil, nil, nil) })
        #expect(cut.text.hasSuffix("\u{2026}") && cut.lines.count == 1 && end > 700 && end <= 784.5 && cut.height == 28)
    }

    /// Of a long one the first rows show, the last going clear, over Show all; opened, all of it over Show less.
    @Test func aLongSearchShowsItsFirstRows() throws {
        let lines: String = (1...4).map { (n: Int) -> String in #"{"n":\#(n),"t":"oak \#(n)"}"# }.joined(separator: ",")
        let files: [String] = (1...5).map { (file: Int) -> String in
            #"{"b":"hits","icon":"file","t":"bed-\#(file).md","path":"/bed-\#(file).md","lines":[\#(lines)]}"#
        }
        let md = "[" + files.joined(separator: ",") + "]"
        func fold(_ open: Bool) -> RichFold { RichFold(more: "Show all 5 files", less: "Show less", open: open, cut: true, rows: 16) }
        let view = try Self.view(try Self.item(md, fold: fold(false)))
        // Sixteen rows are three files with their lines, and the fourth's name.
        let file: CGFloat = 106, shown: CGFloat = 14 + 3 * file + 26, foot: CGFloat = 2 + 24 + 8
        let box = try #require(view.surface.viewport.frame().blocks.flatMap(\.bands).first)
        #expect(box.bottom - box.top == Double(shown) && box.fadeBottom == 32 && box.fadesAll)
        let folded = try Self.height(view)
        #expect(folded == 2 + shown + foot)
        let last = try #require(Self.rows(view).last).block
        #expect(last.controls.map(\.action) == ["unfold"] && last.controls.first?.label == "Show all 5 files")
        let opened = try Self.view(try Self.item(md, fold: fold(true)))
        let boxed = opened.surface.viewport.frame().blocks.contains { !$0.bands.isEmpty }
        #expect(!boxed)
        let whole = try Self.height(opened)
        #expect(whole == 2 + 14 + 5 * file + foot)
        #expect(Self.rows(opened).last?.block.controls.map(\.label) == ["Show less"])
    }

    /// Its rows are buttons: a selection across them leaves them out, unlit, and a copy of them alone leaves the clipboard as it is.
    @Test func noSelectionTakesWhatWasFound() throws {
        let words = { (id: String, text: String) in TranscriptItem(id: id, role: .assistant, kind: .text, string: text) }
        let view = try PageLineTests.view([words("a", "Every oak is by the gate."), try Self.item(Self.two), words("b", "None is in the south bed.")])
        #expect(try RichCopyTests.copy(of: view, from: "by the gate.", to: "None").plain == "by the gate.\n\nNone")
        let surface = view.surface, found = surface.document.itemRange(ofItem: 1)
        surface.selection = TranscriptSelection(anchor: TranscriptPosition(block: found.lowerBound + 1, index: 0), focus: TranscriptPosition(block: found.upperBound - 1, index: 4))
        #expect(surface.selectionClipboard == nil)
        let visible = surface.viewport.frame().blocks
        surface.renderer.build(visible, document: surface.document, overlay: .init(), scale: 1, width: 800)
        let plain = surface.renderer.instances.count
        surface.renderer.build(visible, document: surface.document, overlay: .init(selection: surface.selection), scale: 1, width: 800)
        #expect(surface.renderer.instances.count == plain)
    }

    /// The page's kept rows read back as they were sent.
    @Test func whatWasFoundIsKept() throws {
        let read = #"{"b":"peek","icon":"file.code","t":"beds.ts","path":"/garden/beds.ts","opens":true,"range":"Lines 11–13","from":11,"code":"const beds = 4;"}"#
        let blocks = try JSONDecoder().decode([PageBlock].self, from: Data((Self.two.dropLast() + "," + read + "]").utf8))
        #expect(try JSONDecoder().decode([PageBlock].self, from: JSONEncoder().encode(blocks)) == blocks && blocks.count == 3)
    }
}
#endif
