#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// A code card per kind of fence, as the page draws it (CodeBlock.tsx, codeShape.ts, StreamingCode.tsx): 5f1bf72 gave
/// a header only to the tags it colours, called ```js TypeScript, drew a ```diff in one colour, set a tree's lines 20
/// apart, kept a fence's last empty line and could not scroll a long one (verify on 5f1bf72 and c6a88ce).
@MainActor @Suite("Code cards")
struct CodeCardTests {
    static func document(_ text: String, width: CGFloat = 700, title: String = "") -> TranscriptDocument {
        let document = TranscriptDocument(metrics: .mac, width: width, presenter: MacAgentPanePresenter())
        document.setItems([TranscriptItem(id: "a", role: .assistant, kind: .text, title: title, text: Array(text.utf8))])
        return document
    }

    static func code(_ document: TranscriptDocument) -> [Int] {
        (0..<document.blockCount).filter { document.blocks[$0].kind == .codeLine }
    }

    static func lines(_ text: String) -> [LaidBlock] {
        let document = Self.document(text)
        return code(document).map { document.laidBlock($0).block }
    }

    /// The label a selection copies is the one the header draws.
    @Test(arguments: [("js", "JavaScript"), ("ts", "TypeScript"), ("yaml", "yaml"), ("html", "HTML"), ("diff", "Diff"),
                      ("tsx", "tsx"), ("sh", "Shell"), ("zsh", "zsh"), ("rs", "rs"), ("text", nil), ("", nil)] as [(String, String?)])
    func aTagHasAHeader(tag: String, name: String?) throws {
        let item = TranscriptItem(id: "a", role: .assistant, kind: .text, string: "```\(tag)\nbed = 3\n```\n")
        let document = Self.document(String(decoding: item.text, as: UTF8.self))
        let line = try #require(Self.code(document).first)
        let laid = document.laidBlock(line).block, first = try #require(laid.lines.first)
        #expect(document.presenter.pageCopyPrefix(document.blocks[line], item: item) == name)
        // 32 over the chat's first row, then the header (45.5) or the body's own 13.
        #expect(first.top == 32 + (name == nil ? 13 : 45.5))
        #expect(laid.glyphs.count == 7 + (name?.count ?? 0))
        #expect(laid.controls.map(\.label) == ["Copy", "Wrap lines"])
        #expect(laid.icons.filter(\.revealsOnHover).count == (name == nil ? 2 : 0))
    }

    @Test func aPatchIsColouredByItsMarks() throws {
        let patch = """
            diff --git a/beds.py b/beds.py
            --- a/beds.py
            +++ b/beds.py
            @@ -1,2 +1,2 @@
             row = 1
            -litres = 24
            +litres = 26
            # checked
            """
        let inks = Self.lines("```diff\n\(patch)\n```\n").map { Set($0.glyphs.map(\.color)) }
        let plain: Set = [MacColor.codeText.index]
        // The first line's glyphs are its header's too.
        #expect(inks == [plain, plain, plain, plain, plain, [MacColor.tag.index], [MacColor.string.index], [MacColor.comment.index]])
    }

    /// A tree's lines meet (1.15 of the font), the ones that came before its first box-drawing line too, however its
    /// reply arrives; it has Copy alone.
    @Test func aTreeSetsItsLinesTight() throws {
        let text = "```\ngarden\n├── beds\n│   └── south\n```\n"
        let document = Self.document("")
        for byte in text.utf8 { document.appendText([byte]) }
        let laid = Self.code(document).map { document.laidBlock($0).block }
        #expect(laid.count == 3)
        #expect(laid.allSatisfy { $0.lines.allSatisfy { abs($0.bottom - $0.top - 13.8) < 0.001 } })
        #expect(laid.first?.controls.map(\.label) == ["Copy"])
    }

    /// Streamed a byte at a time a reply's blocks are the ones it has whole, a closed fence's last empty line left out.
    @Test(arguments: ["```sh\nls\n\n```\nDone.\n", "```\n\n```\n", "```yaml\na: 1\n\n\n```\n\n```diff\n+a\n```\n", "```\n┌─┐\n\n```\n"])
    func aStreamedFenceIsTheWholeOne(text: String) {
        let whole = Self.document(text), streamed = Self.document("")
        for byte in text.utf8 { streamed.appendText([byte]) }
        func shape(_ document: TranscriptDocument) -> [String] {
            document.blocks.map { "\($0.kind) \($0.flags.rawValue) \($0.meta) \($0.start)-\($0.end) \($0.extra)" }
        }
        #expect(shape(streamed) == shape(whole))
        for document in [whole, streamed] { for index in 0..<document.blockCount { _ = document.laidBlock(index) } }
        #expect(streamed.totalHeight == whole.totalHeight)
    }

    /// Tabs stop every two characters, as the page's highlighted code (`tab-size: 2`).
    @Test func aTabIsTwoCharacters() throws {
        let lines = Self.lines("```go\n  a\n\ta\nb\ta\n```\n")
        let last = lines.map { $0.glyphs.map(\.x).max() ?? 0 }
        #expect(abs(last[1] - last[2]) < 0.01, "\(last)")
        let first = try #require(lines[2].glyphs.map(\.x).min())
        #expect(abs(last[2] - first - 2 * 7.2246) < 0.01)
    }

    struct Card {
        let view: MetalTranscriptNSView
        let lines: [Int]
        var viewport: TranscriptViewport { view.surface.viewport }
        @MainActor var shown: [TranscriptViewport.VisibleBlock] { viewport.frame().blocks.filter { lines.contains($0.index) } }
        /// A point on the card's line `n`.
        @MainActor func point(_ n: Int, x: CGFloat = 300) throws -> CGPoint {
            let block = try #require(shown.first { $0.index == lines[n] }), line = try #require(block.block.lines.first)
            return CGPoint(x: x, y: block.y + line.top + 10)
        }
    }

    static func card(_ tag: String, _ code: String) throws -> Card {
        let view = try CodeCardDrawTests.view(width: 700, text: "```\(tag)\n\(code)\n```\n")
        _ = view.surface.viewport.frame()
        return Card(view: view, lines: Self.code(view.surface.document))
    }

    /// A card's lines scroll as one, from any of them, as far as its longest: under one thumb, cut at the ring.
    @Test func aCardsLinesScrollTogether() throws {
        let card = try Self.card("python", "short = 1\nlong = \"\(String(repeating: "water ", count: 40))\"\nlast = 2")
        let point = try card.point(0)
        card.view.wheel(by: CGVector(dx: -50, dy: 0), at: point, begins: true)
        #expect(card.shown.map { $0.sideways?.offset } == [50, 50, 50])
        #expect(card.shown.map { $0.block.sideways?.thumb != nil } == [false, false, true])
        #expect(card.shown.last?.sideways?.ink == 1 && card.shown.last?.sideways?.right == 0)
        card.view.wheel(by: CGVector(dx: -100_000, dy: 0), at: point, begins: false)
        // The longest: 7 + 1 + 240 + 1 characters, and its room in the box on both sides.
        let reach = 249 * 7.2246 + 14.72 - (700 - 16 - 1 - 30 - 13)
        let end = try #require(card.shown.first?.sideways?.offset)
        #expect(abs(end - reach) < 0.1, "\(end) \(reach)")
        // The text under the pointer is the scrolled one; the short line's is gone past the card's left edge.
        #expect(card.view.surface.word(at: try card.point(1)) == "water")
        #expect(card.view.surface.word(at: try card.point(0, x: 60)) != "short")
    }

    /// The untagged card's buttons and the veil under them come with the pointer on that card alone, and its first
    /// line keeps clear of them at its end.
    @Test func cornerButtonsShowOnTheirCard() throws {
        let long = String(repeating: "water the south bed ", count: 8) + "end"
        let text = "```\n\(long)\nx\n```\n\nProse.\n\n```\nother\n```\n"
        let view = try CodeCardDrawTests.view(width: 700, text: text)
        let surface = view.surface, document = surface.document
        _ = surface.viewport.frame()
        let lines = Self.code(document), card = Card(view: view, lines: lines)
        // The host registers the pack's icons; any picture stands for one here.
        let dot = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        surface.renderer.atlas.iconSource = { _, _, _ in dot }
        var now = 0.0
        /// The buttons that show once those of the last pointer are gone.
        func icons() -> Int {
            now += 1
            surface.renderer.build(surface.viewport.frame().blocks, document: document,
                                   overlay: .init(hoveredCard: surface.hoveredCard, cards: surface.reveal.inks(now, cards: true) { document.blocks(of: $0) }),
                                   scale: 1, width: 700)
            return surface.renderer.instances.count { $0.kind == 4 }
        }
        #expect(icons() == 0)
        surface.hover(at: try card.point(1), now: now)
        #expect(surface.hoveredCard == lines[0]..<(lines[1] + 1) && icons() == 2)
        let box = try #require(document.laidBlock(lines[0]).block.sideways)
        // Two 26 px buttons and 5 to the ring; the line's end stays 60 + 5 clear.
        #expect(box.veil == 57 && abs(box.content - (163 * 7.2246 + 14.72 + 65)) < 0.1)
        let clips = Set(surface.renderer.instances.filter { $0.kind == 0 && $0.clip.y > 0 }.map(\.clip.y))
        #expect(clips.contains(700 - 16 - 1 - 57) && clips.count <= 2)
        surface.hover(at: nil, now: now)
        #expect(surface.hoveredCard == nil && icons() == 0)
    }

    /// Wrap lines wraps its own card.
    @Test func wrapLinesWrapsItsOwnCard() throws {
        let long = String(repeating: "water the south bed ", count: 8), text = "```sh\n\(long)\n```\n\n```sh\n\(long)\n```\n"
        let offset = try #require(text.range(of: "```sh", options: .backwards)).lowerBound.utf16Offset(in: text)
        let document = Self.document(text, title: MacAgentPaneMarks.wrapTitle("", cards: [offset]))
        let laid = Self.code(document).map { document.laidBlock($0).block }
        #expect(laid.map { $0.lines.count > 1 } == [false, true])
        #expect(laid.map { $0.sideways == nil } == [false, true])
        #expect(laid[1].controls.contains { $0.action == "wrap:\(offset)" })
    }

    /// A selection that runs into a card copies as the page's does: a blank line on leaving a `<p>` only, so none after
    /// a list (verify on 5f1bf72).
    @Test func aListThenACardCopiesWithNoBlankLine() throws {
        func copied(_ before: String, from first: String) throws -> String {
            let document = Self.document(before + "\n\n```python\nbed = 3\n```\n")
            let start = try #require((0..<document.blockCount).first { document.displayText($0).contains(first) })
            let last = try #require(Self.code(document).last)
            return TranscriptSelection(anchor: TranscriptPosition(block: start, index: 0),
                                       focus: TranscriptPosition(block: last, index: 7)).clipboard(in: document).plain
        }
        #expect(try copied("1. dig\n2. water", from: "water").hasSuffix("water\nPython\n\n\nbed = 3"))
        #expect(try copied("Then water:", from: "Then") == "Then water:\n\nPython\n\n\nbed = 3")
    }
}
#endif
