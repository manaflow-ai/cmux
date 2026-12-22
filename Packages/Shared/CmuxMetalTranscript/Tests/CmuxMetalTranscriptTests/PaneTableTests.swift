#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// A reply's table as wide as React's page draws it (`conversation.css` `.cv-table`): the last column's cells have no
/// right padding, and only its header keeps the corner buttons' room (5f1bf72 kept that room on every row, so a table
/// whose last column is wider than its heading drew 56 px too wide and off center).
@MainActor @Suite("Pane table")
struct PaneTableTests {
    /// The table's rules (left, right) and its lines, laid out in a pane `width` wide.
    static func table(_ rows: String, width: CGFloat) throws -> (left: CGFloat, right: CGFloat, block: LaidBlock) {
        let view = try CodeCardDrawTests.view(width: width, text: rows)
        let document = view.surface.document
        let index = try #require((0..<document.blockCount).first { document.blocks[$0].kind == .table })
        let block = document.laidBlock(index).block
        let rules = block.rects.filter { $0.rect.height == 1 }
        return (try #require(rules.map(\.rect.minX).min()), try #require(rules.map(\.rect.maxX).max()), block)
    }

    static func right(_ line: LaidLine) -> CGFloat {
        line.origin.x + CGFloat(CTLineGetTypographicBounds(line.line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line.line))
    }

    @Test func aTableEndsAtItsLastColumnsText() throws {
        let laid = try Self.table("| Bed | Litres per day | Notes |\n|---|---|---|\n| South | 12 | more in July |\n"
            + "| North | 8 | beans like damp roots |\n", width: 800)
        let text = try #require(laid.block.lines.map(Self.right).max())
        #expect(laid.right - text >= 0 && laid.right - text < 1.5, "the rules run \(laid.right - text) past the text")
        // Centered in the column (16 + 14 in on the left, 16 on the right).
        #expect(abs((laid.left - 30) - (800 - 16 - laid.right)) <= 1)
    }

    /// Its rules draw on whole pixels, as a browser's do, wherever its rows end: between two, they came out fainter (verify on
    /// 26550e7: 223 and 237 where the page has 213 and 231).
    @Test(arguments: [1.0, 2.0])
    func itsRulesDrawOnWholePixels(scale: Double) throws {
        let view = try CodeCardDrawTests.view(width: 800, text: "Beds.\n\n| Bed | `Notes` |\n|---|---|\n| South | hose |\n| North | can |\n| East | pail |\n")
        let surface = view.surface, ink = [MacColor.tableRule, .strongRule, .rule].map { surface.renderer.palette[$0.index] }
        surface.viewport.scale = scale
        surface.renderer.build(surface.viewport.frame().blocks, document: surface.document, overlay: .init(), scale: Float(scale), width: 800)
        let rules = surface.renderer.instances.filter { quad in
            quad.kind & 0xFF == 2 && ink.contains { quad.color == SIMD4($0.r, $0.g, $0.b, $0.a) }
        }
        #expect(rules.count >= 3)
        for rule in rules {
            #expect(rule.origin.y == rule.origin.y.rounded() && rule.size.y == Float(scale), "\(rule.origin.y), \(rule.size.y) tall")
            #expect(rule.origin.x == rule.origin.x.rounded() && rule.size.x == rule.size.x.rounded())
        }
    }

    /// A last heading wider than its cells keeps the buttons' room after it.
    @Test func aWideLastHeadingKeepsTheButtonsRoom() throws {
        let laid = try Self.table("| Bed | How it is watered |\n|---|---|\n| South | hose |\n", width: 800)
        let heading = try #require(laid.block.lines.map(Self.right).max())
        #expect(laid.right - heading >= 56 && laid.right - heading < 57.5, "\(laid.right - heading)")
    }

    /// Too wide for the column, a table fills it and wraps: every cell's text stays in the table and no word is cut
    /// while the words fit.
    @Test func aWideTableFillsTheColumnAndWrapsBetweenWords() throws {
        let long = "keep the soil damp until the first leaves open and then water every second morning"
        let laid = try Self.table("| Bed | Notes |\n|---|---|\n| South | \(long) |\n| North | \(long) |\n", width: 330)
        #expect(abs(laid.left - 30) < 0.5 && abs(laid.right - (330 - 16)) < 0.5, "\(laid.left) to \(laid.right)")
        #expect(laid.block.lines.map(Self.right).allSatisfy { $0 <= laid.right + 0.5 })
        let words = Set((long + " Bed Notes South North").split(separator: " ").map(String.init))
        let text = laid.block.text as NSString
        for line in laid.block.lines {
            for word in text.substring(with: line.range).split(whereSeparator: \.isWhitespace) {
                #expect(words.contains(String(word)), "a line cuts a word: \(word)")
            }
        }
    }

    /// The text of every line, trimmed.
    static func lines(_ block: LaidBlock) -> [String] {
        block.lines.map { (block.text as NSString).substring(with: $0.range).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// The tops of the rules, in order: one under each row.
    static func rules(_ block: LaidBlock) -> [CGFloat] { block.rects.filter { $0.rect.height == 1 }.map(\.rect.minY).sorted() }

    /// The page keeps a short path whole and lets one of 24 characters or more end a line after its marks only
    /// (`softBreaksModel.tsx`); CoreText broke both after any `/` (verify on c6a88ce).
    @Test func aPathBreaksWhereThePageBreaksIt() throws {
        let note = "water every second morning until the first leaves open"
        let short = "beds/south/plan.md", long = "gardens/kitchen/raised-beds/south/spring-planting-plan.md"
        let laid = try Self.table("| File | Notes |\n|---|---|\n| \(short) | \(note) |\n| \(long) | \(note) |\n", width: 330)
        let lines = Self.lines(laid.block)
        #expect(lines.contains(short), "\(lines)")
        let pieces = lines.filter { !$0.isEmpty && long.contains($0) }
        #expect(pieces.count > 1 && pieces.joined() == long, "\(lines)")
        #expect(pieces.dropLast().allSatisfy { "/-.".contains($0.last ?? " ") }, "\(pieces)")
    }

    /// A path from the root has no breaks of its own (a file chip or its plain text): only after a hyphen, so one with
    /// none stays whole and its table scrolls (React's 952 px table in a 612 px column).
    @Test func aRootedPathNeverBreaksAtAFolder() throws {
        let path = "/gardens/kitchen/raised_beds/south_terrace/spring_planting_plan.json"
        let laid = try Self.table("| File | Size |\n|---|---|\n| \(path) | 4 KB |\n", width: 330)
        #expect(Self.lines(laid.block).contains(path), "\(Self.lines(laid.block))")
        #expect(laid.block.sideways != nil)
        #expect(PageLineBreaks.isPath("(~/notes/plan.md:12)") && PageLineBreaks.isPath("/a/b/"))
        #expect(!PageLineBreaks.isPath("and/or") && !PageLineBreaks.isPath("/usr") && !PageLineBreaks.isPath("gardens/beds/plan.md"))
    }

    /// A line may not end at a hyphen inside inline code (`codeBreaks`), and may in prose.
    @Test func codeKeepsAHyphenatedNameWhole() throws {
        let laid = try Self.table("| Name | Notes |\n|---|---|\n| `south-bed-tray` | sow in the south-facing bed-side trays first |\n", width: 230)
        #expect(Self.lines(laid.block).contains("south-bed-tray"), "\(Self.lines(laid.block))")
    }

    @Test func aColumnsTextSitsAsItsSeparatorSays() throws {
        let laid = try Self.table("| Bed | Litres a day | Rows |\n|---|---:|:---:|\n| South | 12 | 4 |\n| North | 8 | 16 |\n", width: 800)
        let block = laid.block, text = block.text as NSString
        func line(_ word: String) throws -> LaidLine {
            try #require(block.lines.first { text.substring(with: $0.range).trimmingCharacters(in: .whitespacesAndNewlines) == word })
        }
        #expect(abs(Self.right(try line("12")) - Self.right(try line("Litres a day"))) < 1)
        #expect(abs(Self.right(try line("8")) - Self.right(try line("12"))) < 1)
        func middle(_ line: LaidLine) -> CGFloat { (line.origin.x + Self.right(line)) / 2 }
        #expect(abs(middle(try line("4")) - middle(try line("16"))) < 1)
        #expect(abs(try line("South").origin.x - (try line("North").origin.x)) < 0.01)
    }

    /// A header of blanks draws no row, and the first row keeps the corner buttons' room (`data-headless`).
    @Test func aBlankHeaderDrawsNoRow() throws {
        let laid = try Self.table("| | |\n|---|---|\n| South | hose |\n| North | can |\n", width: 800)
        #expect(Self.rules(laid.block).count == 2)
        #expect(!laid.block.text.hasPrefix("\n") && !laid.block.text.hasPrefix("\t"), "\(laid.block.text)")
        let last = try #require(laid.block.lines.map(Self.right).max())
        #expect(laid.right - last >= 56 && laid.right - last < 57.5, "\(laid.right - last)")
    }

    /// A row with inline code is 42 px and one without 41 (Chromium's line boxes), and code in the header and the
    /// first column is bold as the words there are.
    @Test func codeInATableIsAsTallAndBoldAsThePages() throws {
        let laid = try Self.table("| Name | `kind` |\n|---|---|\n| `south` | `bed` |\n| North | plain |\n", width: 800)
        let rules = Self.rules(laid.block)
        try #require(rules.count == 3)
        #expect(rules[1] - rules[0] == 42 && rules[2] - rules[1] == 41, "\(rules)")
        let text = laid.block.text as NSString
        func bold(_ word: String) throws -> Bool {
            let line = try #require(laid.block.lines.first { text.substring(with: $0.range).contains(word) })
            let run = try #require((CTLineGetGlyphRuns(line.line) as? [CTRun])?.first)
            let font = try #require((CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName])
            return CTFontGetSymbolicTraits(font as! CTFont).contains(.traitBold) // swiftlint:disable:this force_cast
        }
        #expect(try bold("kind") && bold("south"))
        #expect(try !bold("bed"))
    }
}
#endif
