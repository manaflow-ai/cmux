#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// An edit's file in its card, as the page's diff draws it (EditDiff.tsx over `@pierre/diffs`): which lines of its patch are
/// code, their numbers, the lines it leaves out between two hunks, and where the card stands.
@MainActor @Suite("Diff card")
struct DiffCardTests {
    /// One file of an opened edit, as the page sends it. `flags`: ``MacAgentPanePresenter/editFlags(_:)``.
    static func file(_ patch: String, flags: String = "s", numbers: String = "", none: String = "") -> TranscriptItem {
        let fields = ["beds.txt", "+1", "\u{2212}1", flags, numbers, "garden/beds.txt", "-", none]
        return TranscriptItem(id: "file", role: .assistant, kind: .diff,
                              title: MacAgentPaneMarks.file + fields.joined(separator: MacAgentPaneMarks.field) + MacAgentPaneMarks.open,
                              string: patch)
    }

    static func patch(_ hunks: String) -> String { "--- a/garden/beds.txt\n+++ b/garden/beds.txt\n" + hunks }

    static func laid(_ item: TranscriptItem, width: CGFloat = 700) -> [LaidBlock] {
        let document = TranscriptDocument(metrics: .mac, width: width, presenter: MacAgentPanePresenter())
        document.setItems([item])
        return (0..<document.blockCount).map { document.laidBlock($0).block }
    }

    /// The card's lines of code, from the top down.
    static func code(_ item: TranscriptItem) -> [String] { laid(item).filter { !$0.lines.isEmpty }.map(\.text) }

    /// A removed line that begins with `-- ` reads `--- ` in the patch, and an added `++ ` line `+++ `: 5f1bf72 took them for
    /// the file's own two lines and drew neither.
    @Test func aLineOfDashesIsCode() {
        let item = Self.file(Self.patch("@@ -1,3 +1,3 @@\n bed one\n--- old label\n+++ new label\n bed two"))
        #expect(Self.code(item) == ["bed one", "-- old label", "++ new label", "bed two"])
    }

    /// The tints of a changed line.
    static func ink(_ block: LaidBlock) -> Set<MacColor> {
        Set([MacColor.diffAddLine, .diffDeleteLine].filter { color in block.rects.contains { $0.color == color.index } })
    }

    /// An edit whose place in the file is known shows its lines' numbers, a removed one the old file's; a fragment shows none,
    /// and its code starts further left.
    @Test func aKnownEditNumbersItsLines() throws {
        let hunk = Self.patch("@@ -98,3 +99,4 @@\n rose\n-iris\n+lily\n+fern\n moss")
        let bare = Self.laid(Self.file(hunk)).filter { !Self.ink($0).isEmpty }
        let numbered = Self.laid(Self.file(hunk, numbers: MacAgentPanePresenter.numbers(digits: 3, bare: []))).filter { !Self.ink($0).isEmpty }
        #expect(bare.map(\.text) == ["iris", "lily", "fern"] && numbered.map(\.text) == bare.map(\.text))
        #expect(bare.map(\.glyphs.count) == [4, 4, 4])
        // 99, 100 and 101: right-aligned in one column.
        #expect(numbered.map(\.glyphs.count) == [6, 7, 7])
        #expect(Set(numbered.map(\.height)) == [18])
        let start = { (blocks: [LaidBlock]) in blocks.compactMap { $0.lines.first?.origin.x } }
        let shift = try #require(start(numbered).first) - (try #require(start(bare).first))
        // Two characters, a column of four, one more and 2, for the bar's 6.
        #expect(abs(shift - (7 * 7.2246 + 2 - 6)) < 0.1, "\(shift)")
        #expect(Set(start(numbered)).count == 1)
    }

    /// The lines between two hunks, and those over a first hunk further down, are a 24 px strip that counts them; each
    /// edit of the file counts from the file's start.
    @Test func theLinesLeftOutAreCounted() {
        let first = "@@ -4,1 +4,1 @@\n-a\n+b\n@@ -20,1 +20,1 @@\n-c\n+d\n", second = "@@ -3,1 +3,1 @@\n-e\n+f"
        var counts: [Int] = []
        Array((Self.patch(first) + Self.patch(second)).utf8).withUnsafeBufferPointer { text in
            PatchLine.read(text) { _, line in
                if line.kind == .hunk { counts.append(line.number) }
                return true
            }
        }
        #expect(counts == [3, 15, 2])
        let strips = Self.laid(Self.file(Self.patch(first))).filter { block in block.rects.contains { $0.color == MacColor.diffSeparator.index } }
        #expect(strips.map(\.height) == [24, 24])
        // Drawn, not text of the file: a selection copies none of it.
        #expect(strips.allSatisfy { !$0.glyphs.isEmpty && $0.text.isEmpty })
    }

    /// An edit that changes no line says so in the page's words.
    @Test func anEditWithoutLinesSaysSo() {
        let item = Self.file("--- a/garden/beds.txt\n+++ b/garden/beds.txt", none: "No line changes")
        let blocks = Self.laid(item)
        #expect(blocks.last?.text == "No line changes")
        #expect(blocks.map(\.height).reduce(0, +) > 32)
    }

    /// A file of an opened group stands 16 in from the group's hairline, which runs beside all of it without a gap; one of its
    /// own has neither.
    @Test func aGroupsFileHangsOffItsHairline() throws {
        let hunk = Self.patch("@@ -1,1 +1,1 @@\n-rose\n+lily")
        let alone = Self.laid(Self.file(hunk)), grouped = Self.laid(Self.file(hunk, flags: "si"))
        func left(_ blocks: [LaidBlock]) throws -> CGFloat {
            try #require(blocks.flatMap(\.rects).filter { $0.color == MacColor.editCard.index }.map(\.rect.minX).min())
        }
        #expect(try left(grouped) == left(alone) + 16)
        let drawn = grouped.filter { $0.height > 0 }
        for (index, block) in drawn.enumerated() {
            let line = try #require(block.rects.first { $0.color == MacColor.rule.index && $0.rect.width == 1 }, "block \(index)")
            #expect(line.rect.minX == (try left(alone)) - 1 && line.rect.minY == 0 && abs(line.rect.maxY - CGFloat(block.height)) < 0.01, "block \(index)")
        }
        #expect(!alone.contains { $0.rects.contains { $0.color == MacColor.rule.index && $0.rect.width == 1 } })
    }

    /// A block's height before its layout is the one it has after, so a chat above the view does not move as it is read.
    @Test(arguments: ["s", "sw", "si", "c", "cj", "f"])
    func aCardIsAsTallAsItWasTaken(flags: String) {
        let hunks = "@@ -4,2 +4,2 @@\n a\n-b\n+c\n@@ -20,1 +20,1 @@\n-d\n+e\n"
        let item = Self.file(Self.patch(hunks) + Self.patch("@@ -1,1 +1,1 @@\n-f\n+g"), flags: flags, numbers: "2 1")
        let document = TranscriptDocument(metrics: .mac, width: 700, presenter: MacAgentPanePresenter())
        document.setItems([item])
        let changed = (0..<document.blockCount).dropFirst().filter { abs(document.laidBlock($0).heightDelta) > 0.01 }
        #expect(changed.isEmpty, "\(changed.map { "\(document.blocks[$0].kind) \(document.blocks[$0].patch.map { "\($0)" } ?? "")" })")
    }

    /// A long file under its own line shows eight rows, its name staying over them; in the edited-files card, all of them.
    @Test func aLongFileOfItsOwnScrolls() throws {
        let lines = Self.patch("@@ -1,0 +1,40 @@\n") + (1...40).map { "+bed \($0)" }.joined(separator: "\n")
        let own = try ScrollBoxTests.view(Self.file(lines)), shared = try ScrollBoxTests.view(Self.file(lines, flags: "c"))
        #expect(ScrollBoxTests.shown(shared).band == nil && ScrollBoxTests.callHeight(shared) > 40 * 18)
        let band = try #require(ScrollBoxTests.shown(own).band)
        #expect(band.bottom - band.top == 144 && band.fadeBottom == 28 && ScrollBoxTests.shown(own).lines.count == 8)
        let short = try ScrollBoxTests.view(Self.file(Self.patch("@@ -1,0 +1,8 @@\n") + (1...8).map { "+bed \($0)" }.joined(separator: "\n")))
        #expect(ScrollBoxTests.shown(short).band == nil && ScrollBoxTests.callHeight(own) == ScrollBoxTests.callHeight(short))
    }
}
#endif
