#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// The parts of a server call as it came, and of a script (McpCallRows.tsx, conversation.css `.cv-mcp-call`). Up to 7725912b they
/// were drawn as any call's output: headings 10 further from their cards, every line in the quiet ink, and a long part cut to eight lines.
@MainActor @Suite("The parts of an opened server call")
struct CallPartTests {
    typealias Row = MacAgentPanePageRow

    static func part(_ id: String, _ head: String, _ part: Row.Part, _ value: String, ink: [Int]? = nil) -> TranscriptItem {
        var item = ToolDetailTests.item(id, .result, value) { ($0.head, $0.part, $0.wraps) = (head, part, part == .output ? true : nil) }
        let bytes = Array(value.utf8), lines = bytes.split(separator: 10, omittingEmptySubsequences: false).map(\.indices)
        item.ink = ink.flatMap { CodeInk($0, lines: lines, of: bytes) }
        return item
    }

    /// A call opened to its name and `parts`, then the next call: the name's block is 68 under the view's top, the first part 96.
    static func view(_ parts: [TranscriptItem]) throws -> MetalTranscriptNSView {
        let name = PageLineTests.line("name", "mcp__garden__plan_beds", kind: .note) { ($0.names, $0.toggles, $0.icon) = (true, false, "") }
        var named = name
        named.title = MacAgentPaneMarks.roomed(name.title, 2)
        return try PageLineTests.view([PageLineTests.line("call", "Plan the beds", open: true), named] + parts + [PageLineTests.line("next", "Read")])
    }

    /// The top and the foot of the card item `item` draws, in the page.
    static func card(_ view: MetalTranscriptNSView, item: Int) throws -> [CGFloat] {
        let slices = ToolDetailTests.blocks(view, item: item).flatMap { block in
            block.laid.rects.filter { $0.color == MacColor.cardRing.index }.map { $0.rect.offsetBy(dx: 0, dy: block.top) }
        }
        #expect(slices.allSatisfy { $0.minX == 30 && $0.maxX == 784 })
        return [try #require(slices.map(\.minY).min()), try #require(slices.map(\.maxY).max())]
    }

    static func top(_ view: MetalTranscriptNSView, item: Int) throws -> CGFloat { try #require(ToolDetailTests.blocks(view, item: item).first).top }

    @Test func eachPartStandsCloseUnderItsHeading() throws {
        let view = try Self.view([
            Self.part("asked", "Request", .asked, "{\n  \"bed\": 3\n}"), Self.part("script", "Script", .code, "const beds = 3;\nreturn beds;"),
            Self.part("calls", "Calls", .lines, "garden_list\ngarden_plan"), Self.part("came", "Response", .output, "Dry until Friday"),
        ])
        // A 14 px heading and 2, the card's 8, its lines of 17, 8 and 8 more; the calls have no card.
        #expect(try Self.top(view, item: 2) == 96)
        #expect(try Self.card(view, item: 2) == [112, 179])
        #expect(try Self.top(view, item: 3) == 187)
        #expect(try Self.card(view, item: 3) == [203, 253])
        #expect(try Self.top(view, item: 4) == 261)
        let calls = ToolDetailTests.blocks(view, item: 4)
        #expect(calls.allSatisfy { $0.laid.rects.isEmpty })
        #expect(calls.map { $0.top } == [261, 277, 294])
        // An output card starts 4 under its heading, not 2, and has 16 under it to the next part's heading.
        #expect(try Self.top(view, item: 5) == 319)
        #expect(try Self.card(view, item: 5) == [337, 371])
        #expect(try Self.top(view, item: 6) == 387)
        let heads = (2...5).compactMap { ToolDetailTests.blocks(view, item: $0).first?.laid.lines.first }
        #expect(heads.count == 4 && heads.allSatisfy { $0.top == 0 && $0.origin.x == 32 })
        let words = (2...4).compactMap { ToolDetailTests.blocks(view, item: $0).dropFirst().first?.laid.lines.first?.origin.x }
        #expect(words == [38, 38, 32])
    }

    /// A script is in the text's ink but for its tokens, what a call was asked in the quiet one, and how many of a script's calls failed in a
    /// failure's.
    @Test func eachPartIsInThePagesInk() throws {
        let view = try Self.view([
            Self.part("asked", "Request", .asked, "{ }"), Self.part("script", "Script", .code, "const beds\nreturn", ink: [1, 5, 6, 0]),
            Self.part("calls", "Calls", .lines, "garden_list 2 failed", ink: [2, 12, 0, 8, 16]),
        ])
        func inks(_ item: Int) -> [[MacColor?]] {
            ToolDetailTests.blocks(view, item: item).dropFirst().map { block in
                var inks: [MacColor?] = []
                for color in block.laid.glyphs.map({ MacColor(rawValue: $0.color) }) where inks.last != color { inks.append(color) }
                return inks
            }
        }
        #expect(inks(2) == [[.muted]])
        #expect(inks(3) == [[.keyword, .text], [.text]])
        #expect(inks(4) == [[.muted, .failure]])
    }

    /// Past 240 px a part scrolls in a card that tall, all of which fades out over its last 28 px while more lies under them: its words, its
    /// fill, and its ring around the corners.
    @Test func aLongPartFadesOutAtItsCardsFoot() throws {
        func value(_ lines: Int) -> String { (1...lines).map { "bed \($0)" }.joined(separator: "\n") }
        let short = try Self.view([Self.part("asked", "Request", .asked, value(13))]), long = try Self.view([Self.part("asked", "Request", .asked, value(60))])
        #expect(short.surface.viewport.frame().blocks.allSatisfy { $0.bands.isEmpty })
        // From 112 on: thirteen lines of 17 between paddings of 8, or 240; and 8 under it.
        #expect(try Self.top(short, item: 3) == 357)
        #expect(try Self.top(long, item: 3) == 360)
        func foot() throws -> (fades: Set<Float>, rings: [Float]) {
            let blocks = long.surface.viewport.frame().blocks, renderer = long.surface.renderer
            renderer.build(blocks, document: long.surface.document, overlay: .init(), scale: 1, width: 800)
            func height(_ quad: QuadInstance) -> Float { renderer.bands[Int(quad.kind >> 8)].inner.y - renderer.bands[Int(quad.kind >> 8)].inner.x }
            let held = renderer.instances.filter { $0.kind >> 8 != 0 }, tall = held.map { height($0) }.max() ?? 0
            #expect(!held.isEmpty)
            // The card's lines are in the box; its head and its foot are beside it.
            return (Set(held.filter { height($0) == tall }.map { renderer.bands[Int($0.kind >> 8)].inner.w }), held.filter { $0.stroke > 0 && $0.corners == 12 }.map { renderer.bands[Int($0.kind >> 8)].inner.w })
        }
        let cut = try foot()
        #expect(cut.fades == [28] && cut.rings == [28])
        long.surface.document.scrollBox("asked", by: 10_000)
        let ended = try foot()
        #expect(ended.fades == [0] && ended.rings.isEmpty)
        #expect(long.surface.viewport.frame().blocks.contains { $0.block.text == "bed 60" })
    }

    /// Find reads a call once: what its Raw opened says the same words over.
    @Test func findLeavesOutWhatRawOpened() throws {
        var raw = Self.part("raw", "Request", .asked, "north")
        raw.searched = 0..<0
        let view = try Self.view([Self.part("asked", "Request", .asked, "north"), raw])
        let colors = TranscriptFind.Colors(match: RGBA(1, 0, 0, 0.5), current: RGBA(0, 1, 0, 1), ink: RGBA(0, 0, 1, 1))
        view.surface.setFind(TranscriptFind(words: "north", current: nil, step: "1", colors: colors))
        let document = view.surface.document
        let found = (0..<document.blockCount).filter { !view.surface.finder.ranges(in: $0).isEmpty }.map { document.items[Int(document.blocks[$0].item)].id }
        #expect(found == ["asked"])
    }
}
#endif
