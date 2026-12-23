#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// Code in the colours the page read for it (``CodeInk``): Metal's own tokenizer knows nine languages and drew the rest, YAML
/// and CSS among them, in one colour where React colours them.
@MainActor @Suite("Code colours from the page")
struct CodeInkTests {
    /// Each line's characters by colour, one letter for each glyph.
    private static func inks(_ document: TranscriptDocument, _ kind: BlockKind, _ letters: [MacColor: Character]) -> [String] {
        (0..<document.blockCount).filter { document.blocks[$0].kind == kind }.compactMap { index in
            let laid = document.laidBlock(index).block
            guard let line = laid.lines.first else { return nil }
            let by = Dictionary(uniqueKeysWithValues: letters.map { ($0.key.index, $0.value) })
            // A card's first line has its header's words too, further down in the list.
            return String(laid.glyphs.prefix(CTLineGetGlyphCount(line.line)).map { by[$0.color] ?? "?" })
        }
    }

    @Test func aCardIsDrawnInTheColoursItIsGiven() throws {
        let code = "bed: 3\n# \u{1F331} ok\nplain\n**x**"
        let document = try PageReplyTests.view([.paragraph("Beds:"), PageReplyTests.code(code, "yaml", label: "yaml")]).surface.document
        let letters: [MacColor: Character] = [.codeText: ".", .type: "t", .constant: "3", .comment: "#", .inkStrong: "b"]
        #expect(Self.inks(document, .codeLine, letters) == ["......", String(repeating: ".", count: 6), ".....", "....."])
        let height = document.totalHeight, paragraph = document.isLaidOut(0)
        // Lengths are UTF-16: the plant is two.
        let runs = [3, 3, 1 + 6, 2, 0, 1, 1 + 3, 1, 7, 1 + 8 + 32, 0, 1, 5, 1 + 11 + 64]
        let lines = [0..<6, 7..<16, 17..<22, 23..<28]
        let ink = try #require(CodeInk(runs, lines: lines, of: Array(code.utf8)))
        document.setInk(ink, item: 0, card: "1")
        #expect(document.isLaidOut(0) == paragraph)
        #expect(Self.inks(document, .codeLine, letters) == ["ttt..3", "######", ".....", "bbbbb"])
        #expect(document.totalHeight == height)
        // The same runs, read as none: the page answers so for what it does not colour.
        document.setInk(CodeInk(), item: 0, card: "1")
        #expect(Self.inks(document, .codeLine, letters)[0] == "......")
    }

    /// A patch's lines are coloured past their marks, a removed one and an added one each by its own; the rest of them is the text's
    /// colour, not a code card's (#000000 where Metal drew #191A1A, verify/6a9900de.md section 5).
    @Test func aPatchIsDrawnInTheColoursItIsGiven() throws {
        let patch = DiffCardTests.patch("@@ -1,2 +1,2 @@\n bed: 1\n-row: 2\n+row: x")
        let document = TranscriptDocument(metrics: .mac, width: 700, presenter: MacAgentPanePresenter())
        document.setItems([DiffCardTests.file(patch)])
        let letters: [MacColor: Character] = [.text: ".", .type: "t", .constant: "3", .string: "s"]
        #expect(Self.inks(document, .diffLine, letters) == ["......", "......", "......"])
        var lines: [Range<Int>] = []
        Array(patch.utf8).withUnsafeBufferPointer { text in
            PatchLine.read(text) { range, line in if line.kind == .code { lines.append(range) }; return true }
        }
        let runs = [1, 3, 7, 3, 3, 7, 2, 0, 1, 4, 3, 3, 7, 2, 0, 1, 3]
        document.setInk(try #require(CodeInk(runs, lines: lines, after: 1, of: Array(patch.utf8))), item: 0, card: nil)
        #expect(Self.inks(document, .diffLine, letters) == ["ttt...", "ttt..3", "ttt..s"])
    }

    /// An answer that is not lines of runs colours nothing.
    @Test(arguments: [[2, 3, 7], [-1], [1, 3, 900], [1, -3, 7]])
    func brokenRunsAreRefused(_ runs: [Int]) {
        #expect(CodeInk(runs, lines: [0..<6], of: Array("bed: 3".utf8)) == nil)
    }
}
#endif
