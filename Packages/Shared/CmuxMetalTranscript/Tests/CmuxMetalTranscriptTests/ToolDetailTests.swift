#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// An opened call's Input and Output cards stand where the page's rules put them (conversation.css `.cv-tool-detail`): up to
/// 768eb1fe the arguments were not drawn, and the output stood in their place.
@MainActor @Suite("Tool detail")
struct ToolDetailTests {
    typealias Row = MacAgentPanePageRow

    static func item(_ id: String, _ kind: Row.Kind, _ value: String, room: Double = 0, _ change: (inout Row) -> Void = { _ in }) -> TranscriptItem {
        TranscriptItem(id: id, role: .assistant, kind: .tool, title: title(kind, room: room, change), string: value)
    }

    static func title(_ kind: Row.Kind, room: Double = 0, _ change: (inout Row) -> Void) -> String {
        var row = Row(kind: kind)
        change(&row)
        return MacAgentPaneMarks.roomed(row.title, room) + MacAgentPaneMarks.open
    }

    /// A call opened to two arguments and an output, then the next call: its first row's top is 32 under the view's.
    static func call(_ value: String = "docs/beds.txt", last: String = "How many beds there are") -> [TranscriptItem] {
        [PageLineTests.line("call", "Read", open: true),
         item("in:path", .field, value, room: 2) { ($0.head, $0.label, $0.more) = ("Input", "path", true) },
         item("in:why", .field, last) { ($0.label, $0.joins, $0.prose) = ("why", true, true) },
         item("out", .result, "12") { ($0.head, $0.word, $0.wraps) = ("Output", "Copy output", true) },
         PageLineTests.line("next", "Read")]
    }

    static func blocks(_ view: MetalTranscriptNSView, item: Int) -> [(top: CGFloat, laid: LaidBlock)] {
        let document = view.surface.document
        return document.itemRange(ofItem: item).map { (CGFloat(document.top(of: $0)), document.laidBlock($0).block) }
    }

    @Test func eachPartStandsWhereThePagesDoes() throws {
        let view = try PageLineTests.view(Self.call()), blocks = (0..<5).flatMap { Self.blocks(view, item: $0) }
        let lines = Set(blocks.flatMap { block in block.laid.glyphs.map { Double(block.top) + Double($0.y) } }).sorted()
        // The line; "Input", "path" and its value; "why" and its value; "Output" and what came back; the next line.
        #expect(lines == [53, 86, 116, 136, 168, 189, 226, 259, 309])
        // Each card is one piece from its top to its foot, a pixel's line between the two arguments.
        let slices = blocks.flatMap { block in block.laid.rects.filter { $0.color == MacColor.cardRing.index }.map { $0.rect.offsetBy(dx: 0, dy: block.top) } }
            .sorted { ($0.minY, -$0.height) < ($1.minY, -$1.height) }
        var cards: [CGRect] = []
        for slice in slices {
            if let last = cards.last, slice.minY <= last.maxY + 0.001 { cards[cards.count - 1] = last.union(slice) } else { cards.append(slice) }
        }
        #expect(cards.map { [$0.minX, $0.maxX, $0.minY, $0.maxY] } == [[30, 784, 98, 202], [30, 784, 238, 272]])
        #expect(slices.contains(CGRect(x: 30, y: 149, width: 754, height: 1)))
        // Copy is at the heading's end, and always there.
        let copies = blocks.flatMap { block in block.laid.controls.filter { $0.action == "copy" }.map { $0.rect.offsetBy(dx: 0, dy: block.top) } }
        #expect(copies == [CGRect(x: 760, y: 210, width: 24, height: 24)])
        #expect(blocks.flatMap(\.laid.icons).contains { $0.name == MacAgentPaneMarks.icon("action.copy") && $0.isDrawn(hovered: false) })
    }

    /// An MCP call's machine name stands over its cards and Raw under them (McpCallRows.tsx), each in its own small type: up to
    /// 65217beb both were rows of the reply's size, 32 tall.
    @Test func aCallsNameAndRawStandAroundItsCards() throws {
        func note(_ id: String, _ label: String, _ change: (inout Row) -> Void) -> TranscriptItem {
            var row = Row(kind: .note)
            row.label = label
            change(&row)
            return TranscriptItem(id: id, role: .assistant, kind: .tool, title: MacAgentPaneMarks.roomed(row.title, 2), string: "")
        }
        var items = [PageLineTests.line("call", "Create a bed", open: true), note("name", "mcp__garden__create_bed") { $0.names = true }]
        items.append(Self.item("in:path", .field, "north") { ($0.head, $0.label) = ("Input", "bed") })
        items.append(Self.item("out", .result, "12") { ($0.head, $0.word, $0.wraps) = ("Output", "Copy output", true) })
        items.append(note("raw", "Raw") { ($0.raw, $0.toggles, $0.icon) = (true, true, "code") })
        items.append(PageLineTests.line("next", "Read"))
        let view = try PageLineTests.view(items), name = try #require(Self.blocks(view, item: 1).first), input = try #require(Self.blocks(view, item: 2).first)
        // The call's line and 4 under it; 2, the name, and 12 to the heading.
        #expect(name.top == 68 && name.laid.lines.first?.origin.x == 32 && input.top == 68 + 2 + 14 + 12)
        #expect(name.laid.text == "mcp__garden__create_bed" && name.laid.lines.first?.top == 2)
        let output = Self.blocks(view, item: 3), raw = try #require(Self.blocks(view, item: 4).first), next = try #require(Self.blocks(view, item: 5).first)
        let card = try #require(output.flatMap { block in block.laid.rects.filter { $0.color == MacColor.cardRing.index }.map { $0.rect.maxY + block.top } }.max())
        let button = try #require(raw.laid.controls.first)
        #expect(raw.top + button.rect.minY == card + 18 && button.rect.height == 16 && next.top == raw.top + button.rect.maxY + 8)
        #expect(raw.laid.icons.map(\.name) == ["code", "disclosure.collapsed"].map(MacAgentPaneMarks.icon) && raw.laid.icons.first?.rect.minX == 30)
        #expect(button.action == "toggle" && button.hoverInk == MacColor.text.index && button.rect.minX == 30)
    }

    /// An argument taller than 168 px scrolls in a box that tall, and what follows stands as if it were no longer.
    @Test func aLongArgumentScrollsInItsOwnBox() throws {
        func value(_ lines: Int) -> String { (1...lines).map { "bed \($0)" }.joined(separator: "\n") }
        let short = try PageLineTests.view(Self.call(value(9))), long = try PageLineTests.view(Self.call(value(60)))
        func boxes(_ view: MetalTranscriptNSView) -> [PageHeights.Band] { view.surface.viewport.frame().blocks.flatMap(\.bands) }
        #expect(boxes(short).isEmpty)
        let box = try #require(boxes(long).first)
        #expect(box.bottom - box.top == 168 && box.fadeBottom == 28 && box.fadeTop == 0)
        // Nine lines of 17, then 168: the next argument is 15 further down.
        #expect(try #require(Self.blocks(long, item: 2).first).top - #require(Self.blocks(short, item: 2).first).top == 15)
        #expect(ScrollBoxTests.shown(long).lines.last == "bed 10")
        long.surface.document.scrollBox("in:path", by: 10_000)
        #expect(ScrollBoxTests.shown(long).lines.last == "bed 60")
    }

    /// A Markdown argument reads as a value: its headings no larger than its words, 16 between its blocks.
    @Test func aMarkdownArgumentIsSetClose() throws {
        let blocks: [PageBlock] = [.heading(2, "Goal"), .paragraph("Plant"), .list(first: nil, items: [PageListItem("Oak")]), .paragraph("Water")]
        var items = Self.call()
        items[1] = TranscriptItem(id: "in:path", role: .assistant, kind: .tool,
                                  title: Self.title(.field, room: 2) { ($0.head, $0.label, $0.more) = ("Input", "plan", true) }, rich: PageReply(blocks, field: true).rich)
        let view = try PageLineTests.view(items), field = Self.blocks(view, item: 1)
        let lines = field.dropFirst().flatMap { block in block.laid.lines.map { (Double(block.top + $0.top), Double($0.bottom - $0.top)) } }
        #expect(lines.map(\.0) == [124, 162.75, 201.5, 240.25] && lines.allSatisfy { $0.1 == 22.75 })
        // 4 under the last paragraph too, then the field's own 8.
        #expect(try #require(Self.blocks(view, item: 2).first).top == 275)
    }
}
#endif
