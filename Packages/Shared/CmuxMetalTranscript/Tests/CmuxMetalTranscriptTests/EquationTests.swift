#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import CoreText
import Testing

/// Equations as the page typesets them (conversation.css `.cv-math`, KaTeX), drawn from its measures of them. Up to 6a9900de their
/// TeX was drawn.
@MainActor @Suite("Equations")
struct EquationTests {
    /// Three letters 14 apart in text 14 large, 21 over the baseline and 14 under it.
    private static let sum = #"{"tex":"a+b","w":3000,"up":1500,"down":1000,"fonts":["Main"],"ink":[{"g":[[0,1000,0,"xyz",0,1000,2000]]}]}"#
    private static let line = #"{"tex":"a+b","block":true,"w":3000,"up":1000,"down":500,"fonts":["Main"],"ink":[{"g":[[0,1000,0,"xyz",0,1000,2000]]}]}"#
    private static let inline = #"{"t":"a+b","tex":"a+b"}"#, alone = #"{"t":"a+b","tex":"a+b","block":true}"#

    static func typeset(_ equations: String...) throws -> [Equation: EquationLayout] {
        let page = try JSONDecoder().decode([MacPageEquation].self, from: Data("[\(equations.joined(separator: ","))]".utf8))
        return Dictionary(uniqueKeysWithValues: page.compactMap { page in page.layout([:]).map { (page.equation, $0) } })
    }

    /// A message of `blocks`, and it laid out with `equations`.
    static func laid(_ blocks: String, width: CGFloat = 800, _ equations: String...) throws -> (view: MetalTranscriptNSView, block: LaidBlock) {
        let view = try ReplyPictureTests.view("[\(blocks)]", width: width)
        for equation in equations { view.surface.setEquations(try typeset(equation)) }
        for index in 0..<view.surface.document.blockCount { _ = view.surface.document.laidBlock(index) }
        return (view, view.surface.document.laidBlock(0).block)
    }

    /// The column of a view 800 wide.
    private static var column: (left: CGFloat, width: CGFloat) {
        let column = MacAgentPanePresenter().column(800)
        return (column.left, column.right - column.left)
    }

    private static func x(_ line: LaidLine, _ index: Int) -> CGFloat { line.origin.x + CTLineGetOffsetForStringIndex(line.line, index, nil) }

    // MARK: In the page's own fonts

    /// What the page sent for 19 equations, and its 10 fonts (`MetalTranscript/page-math.json`, recorded in Chromium): each character
    /// is in the font the page has it in and ends inside its equation, every root, brace and arrow is an outline, and the one that
    /// cannot be typeset stays its source.
    @Test func thePagesEquationsAreInItsFonts() throws {
        struct Recorded: Decodable { var math: [MacPageEquation], fonts: [MacPageFont] }
        let packages = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: packages.appending(path: "macOS/CmuxNext/Tests/Fixtures/MetalTranscript/page-math.json"))
        let page = try JSONDecoder().decode(Recorded.self, from: data)
        let faces = Dictionary(uniqueKeysWithValues: page.fonts.compactMap { font in font.face.map { (font.name, $0) } })
        #expect(page.math.count == 19 && faces.count == 10)
        var layouts: [Equation: EquationLayout] = [:], outlines = 0
        for equation in page.math {
            #expect(equation.families.allSatisfy { faces[$0] != nil }, "\(equation.tex)")
            guard let layout = equation.layout(faces) else { continue }
            layouts[equation.equation] = layout
            let characters = (equation.ink ?? []).flatMap { $0.g ?? [] }.reduce(0) { $0 + $1.text.unicodeScalars.count }
            #expect(layout.ink.words.reduce(0) { $0 + $1.glyphs.count } == characters, "\(equation.tex)")
            for words in layout.ink.words {
                #expect((CTFontCopyFamilyName(words.font) as String).hasPrefix("KaTeX_"), "\(equation.tex): \(words.font)")
                let drawn = CTFontCreateCopyWithAttributes(words.font, words.size, nil, nil)
                for (glyph, x) in words.glyphs {
                    let right = x + CGFloat(withUnsafePointer(to: glyph) { CTFontGetAdvancesForGlyphs(drawn, .horizontal, $0, nil, 1) })
                    #expect(x >= 0 && right <= layout.width + 0.001, "\(equation.tex): \(glyph) ends at \(right) of \(layout.width)")
                }
            }
            for outline in layout.ink.outlines { outlines += SVGPath.path(outline.path).boundingBox.isEmpty ? 0 : 1 }
        }
        #expect(layouts.count == 18 && layouts[Equation("\\frac{1", block: true)] == nil)
        #expect(outlines == 15)
    }

    // MARK: Where it stands

    /// It is on its line's baseline, makes the line as tall as it needs, and the words after it start where it ends. Until it comes
    /// its source is there, and the view wants it.
    @Test func anEquationStandsAmongItsWords() throws {
        let (view, source) = try Self.laid(#"{"b":"p","i":["Say ",\#(Self.inline)," now."]}"#)
        let document = view.surface.document, before = try #require(source.lines.first)
        // A line with code on it, as the source is.
        #expect(before.bottom - before.top == 23.75)
        #expect(document.equationsWaiting(in: 0..<1) == [Equation("a+b")])

        view.surface.setEquations(try Self.typeset(Self.sum))
        let block = document.laidBlock(0).block, line = try #require(block.lines.first)
        #expect(block.text == source.text && document.equationsWaiting(in: 0..<1).isEmpty)
        #expect(line.origin.y - line.top == 21 && line.bottom - line.top == 35)
        let from = Self.x(line, 4), ink = block.glyphs.suffix(3)
        #expect(abs(Self.x(line, 7) - from - 42) < 0.001)
        #expect(ink.map { CGFloat($0.y) } == [line.origin.y, line.origin.y, line.origin.y])
        #expect(zip(ink, [0, 14, 28] as [CGFloat]).allSatisfy { abs(CGFloat($0.x) - from - $1) < 0.01 }, "\(ink.map(\.x)) from \(from)")
        // The same one again changes nothing.
        let again = document.setEquations(try Self.typeset(Self.sum))
        #expect(!again)
    }

    /// A line never ends inside one, wherever it falls; one wider than the column has a line to itself and runs past it.
    @Test func noLineEndsInsideOne() throws {
        for count in 0..<12 {
            let words = String(repeating: "oak ", count: count), start = (words as NSString).length
            let (_, block) = try Self.laid(#"{"b":"p","i":["\#(words)",\#(Self.inline)," elm ash birch"]}"#, width: 300, Self.sum)
            let line = try #require(block.lines.first { NSLocationInRange(start, $0.range) })
            #expect(NSMaxRange(line.range) >= start + 3 && Self.x(line, start + 3) <= 284.01, "\(count): \(line.range), to \(Self.x(line, start + 3))")
        }
        let wide = Self.sum.replacingOccurrences(of: #""w":3000"#, with: #""w":30000"#)
        let (_, block) = try Self.laid(#"{"b":"p","i":["oak ",\#(Self.inline)," elm"]}"#, width: 300, wide)
        #expect(block.lines.map(\.range) == [NSRange(location: 0, length: 4), NSRange(location: 4, length: 4), NSRange(location: 8, length: 3)])
        #expect(block.sideways == nil)
    }

    /// `$$...$$` among words is in the middle of a line of its own, 6 from the lines around it and 2 more in its own box.
    @Test func aDisplayedOneHasALineOfItsOwn() throws {
        let (_, block) = try Self.laid(#"{"b":"p","i":["One ",\#(Self.alone)," two"]}"#, Self.line)
        #expect(block.lines.count == 3)
        let top = try #require(block.lines.first).top
        let tops: [CGFloat] = block.lines.map { $0.top - top }, bottoms: [CGFloat] = block.lines.map { $0.bottom - top }
        #expect(tops == [0, 28.75, 59.75])
        #expect(bottoms == [22.75, 53.75, 82.5])
        #expect(block.lines[1].origin.y - top == 44.75)
        let first = try #require(block.glyphs.suffix(3).first)
        #expect(abs(CGFloat(first.x) - Self.column.left - (Self.column.width - 42) / 2) < 0.01 && CGFloat(first.y) == block.lines[1].origin.y)
        #expect(block.sideways == nil)

        // A block of its own has no more room than its box's.
        let (_, own) = try Self.laid(#"{"b":"m","tex":"a+b"}"#, Self.line)
        let line = try #require(own.lines.first), letter = try #require(own.glyphs.first)
        #expect(own.lines.count == 1 && line.bottom - line.top == 25 && line.origin.y - line.top == 16)
        #expect(letter.x == first.x)
    }

    /// One wider than the column starts at its left and scrolls there; the words beside it stay.
    @Test func aWideOneScrolls() throws {
        let wide = Self.line.replacingOccurrences(of: #""w":3000"#, with: #""w":100000"#)
        let (view, block) = try Self.laid(#"{"b":"p","i":["One ",\#(Self.alone)," two"]}"#, wide)
        let box = try #require(block.sideways)
        #expect(box.rect.minX == Self.column.left && box.rect.width == Self.column.width && box.content == 1400)
        let ink = block.glyphs.count - 3
        #expect(abs(CGFloat(block.glyphs[ink].x) - Self.column.left) < 0.01 && box.shared == ink..<ink + 3)
        func drawn() -> [Float] {
            let surface = view.surface
            surface.renderer.build(surface.viewport.frame().blocks, document: surface.document, overlay: .init(), scale: 1, width: 800)
            return surface.renderer.instances.filter { $0.kind & 0xFF == 0 }.map(\.origin.x)
        }
        let before = drawn(), top = view.surface.viewport.frame().blocks.first?.y ?? 0
        view.wheel(by: CGVector(dx: -10, dy: 0), at: CGPoint(x: 300, y: CGFloat(top) + box.rect.midY), begins: true)
        let after = drawn()
        #expect(before.count == after.count && zip(before, after).filter { $0 != $1 }.map { $0 - $1 } == [10, 10, 10])
    }

    /// In a table's cell it is as wide as its column has to be.
    @Test func oneInATableIsInItsCell() throws {
        let table = #"{"b":"t","head":["Bed","Sum"],"rows":[["South",[\#(Self.inline)]]]}"#
        let (_, block) = try Self.laid(table, Self.sum)
        let start = (block.text as NSString).range(of: "a+b").location, line = try #require(block.lines.first { NSLocationInRange(start, $0.range) })
        let ink = block.glyphs.suffix(3).map { CGFloat($0.x) }, from = Self.x(line, start)
        #expect(ink.count == 3 && abs(ink[0] - from) < 0.01 && abs(Self.x(line, start + 3) - from - 3 * (ink[1] - ink[0])) < 0.01, "\(ink)")
        #expect(block.equations.ranges == [NSRange(location: start, length: 3)])
    }

    /// Those over the reader come without moving what they read.
    @Test func whatIsReadStaysWhenTheyCome() throws {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: 800, height: 400))
        view.setItems(try (0..<12).map { index in
            var item = try ReplyPictureTests.reply(#"[{"b":"p","i":"Bed \#(index)."},{"b":"m","tex":"a+b"},{"b":"p","i":"\#(String(repeating: "Dry again. ", count: 40))"}]"#)
            item.id = "m\(index)"
            return item
        })
        let surface = view.surface, document = surface.document
        for index in 0..<document.blockCount { _ = document.laidBlock(index) }
        let bed = try #require((0..<document.blockCount).first { document.laidBlock($0).block.text == "Bed 6." }), height = document.totalHeight
        surface.setOffset(document.top(of: bed) - 10, byReader: true)
        let before = try #require(surface.viewport.frame().blocks.first { $0.index == bed })
        surface.setEquations(try Self.typeset(Self.line.replacingOccurrences(of: #""up":1000"#, with: #""up":9000"#)))
        // What is over the view is laid out as the app does it: what it reads stays.
        _ = surface.viewport.depth(below: 0)
        let after = try #require(surface.viewport.frame().blocks.first { $0.index == bed })
        for index in 0..<document.blockCount { _ = document.laidBlock(index) }
        #expect(document.totalHeight > height + 1000 && abs(after.y - before.y) < 0.5, "\(before.y) to \(after.y)")
    }

    // MARK: Selecting it

    /// It is selected, marked by a search, stepped over and copied whole.
    @Test func oneIsSelectedWhole() throws {
        let host = try PaneHost(items: [try ReplyPictureTests.reply(#"[{"b":"p","i":["Say ",\#(Self.inline)," now."]}]"#)])
        host.view.surface.setEquations(try Self.typeset(Self.sum))
        let block = host.document.laidBlock(0).block, line = try #require(block.lines.first), from = Self.x(line, 4)
        // Before its middle it is not reached yet.
        #expect(block.index(at: CGPoint(x: from + 15, y: line.origin.y)) == 4 && (5...6).contains(block.index(at: CGPoint(x: from + 30, y: line.origin.y))))
        for part in [4..<5, 5..<6, 6..<7] {
            let marked = [block.selectionRects(part.lowerBound, part.upperBound, contentWidth: 800), block.markRects(part)].flatMap { $0 }
            #expect(marked.count == 2 && marked.allSatisfy { abs($0.minX - from) < 0.01 && abs($0.width - 42) < 0.01 }, "\(marked)")
        }

        try host.drag(from: host.find("Say"), to: host.find("a+b", offset: 1))
        #expect(host.view.surface.selectionClipboard?.plain == "Say $a+b$")
        try host.click(host.find("a+b"), count: 2)
        let whole = try #require(host.view.surface.selection)
        #expect(whole.lower.index == 4 && whole.upper.index == 7)

        try host.click(host.find("a+b", offset: -1), count: 1)
        var steps: [Int] = []
        for _ in 0..<3 {
            try host.key(124, .shift)
            steps.append(host.view.surface.selection?.focus.index ?? -1)
        }
        #expect(steps == [4, 7, 8])
        for _ in 0..<2 { try host.key(123, .shift) }
        #expect(host.view.surface.selection?.focus.index == 4)
    }

    // MARK: Its ink

    /// Letters, lines and outlines in a colour of their own draw in it, the rest in the words'; a long outline is some side by side.
    @Test func itsInkHasItsColours() throws {
        let ink = ##"[{"c":"#ff0000","r":[[0,-500,3000,40]],"g":[[0,1000,0,"x",0]],"p":[[0,-1000,20000,1000,10000,1000,0,-1000,"M0 0h2v1h-2z"]]},{"g":[[0,1000,0,"y",1000]]}]"##
        let (view, block) = try Self.laid(#"{"b":"p","i":["Say ",\#(Self.inline)]}"#, #"{"tex":"a+b","w":3000,"up":1500,"down":1000,"fonts":["Main"],"ink":\#(ink)}"#)
        let line = try #require(block.lines.first), surface = view.surface, top = try #require(surface.viewport.frame().blocks.first).y
        surface.renderer.atlas.reset(scale: 1)
        surface.renderer.build(surface.viewport.frame().blocks, document: surface.document, overlay: .init(), scale: 1, width: 800)
        let red = surface.renderer.instances.filter { $0.color == SIMD4(1, 0, 0, 1) }
        let rule = red.filter { $0.kind & 0xFF == 2 }, from = Float(Self.x(line, 4)), baseline = Float(top) + Float(line.origin.y)
        #expect(red.filter { $0.kind & 0xFF == 0 }.count == 1)
        #expect(rule.map(\.size) == [SIMD2((from + 42).rounded() - from.rounded(), 1)] && rule.map(\.origin) == [SIMD2(from.rounded(), (baseline - 7).rounded())], "\(rule)")
        #expect(red.filter { $0.kind & 0xFF == 4 }.map(\.size) == [SIMD2(256, 14), SIMD2(24, 14)])
        let letters = surface.renderer.instances.filter { $0.kind & 0xFF == 0 && $0.color != SIMD4(1, 0, 0, 1) }
        #expect(Set(letters.map(\.color)).count == 1 && letters.count >= 4)
    }

    /// Its lines are on whole pixels as Chromium paints them: from its rounded start to its rounded end, as thick as rounded down,
    /// one at least; the lower and right border of a box from its other side; dashes that end where it does.
    @Test func itsLinesAreOnWholePixels() {
        typealias Line = (at: SIMD2<Float>, size: SIMD2<Float>)
        func rule(_ how: PlacedRect.Rule, _ x: Float, _ y: Float, _ width: Float, _ height: Float) -> [Line] {
            TranscriptRenderer.rule(how, SIMD2(x, y), SIMD2(width, height))
        }
        func same(_ lines: [Line], _ at: SIMD2<Float>, _ size: SIMD2<Float>) -> Bool { lines.count == 1 && lines[0].at == at && lines[0].size == size }
        #expect(same(rule(.solid, 10.4, 5.6, 42.3, 0.56), SIMD2(10, 6), SIMD2(43, 1)))
        #expect(same(rule(.solid, 10.4, 5.6, 0.56, 42.3), SIMD2(10, 6), SIMD2(1, 42)))
        #expect(same(rule(.solid, 0, 5.2, 30, 2.9), SIMD2(0, 5), SIMD2(30, 2)))
        // It ends on the pixel its box does.
        #expect(same(rule(.ending, 0, 5.4, 30, 1.3), SIMD2(0, 6), SIMD2(30, 1)))
        #expect(same(rule(.solid, 0, 5.4, 30, 1.3), SIMD2(0, 5), SIMD2(30, 1)))
        let dashes = rule(.dashed, 0, 5, 20, 1)
        #expect(dashes.count == 4 && dashes.allSatisfy { $0.size == SIMD2(3, 1) && $0.at.y == 5 })
        #expect(dashes.last.map { abs($0.at.x + $0.size.x - 20) < 0.01 } == true)
    }

    /// Outlines come as SVG path data: every command KaTeX's have, one after another with no letter, and numbers that touch.
    @Test func outlinesAreReadAsSVGPaths() throws {
        func same(_ one: String, _ other: String) -> Bool {
            func parts(_ data: String) -> [CGFloat] {
                var out: [CGFloat] = []
                SVGPath.path(data).applyWithBlock { element in
                    let kind = element.pointee.type, count = kind == .addCurveToPoint ? 3 : kind == .addQuadCurveToPoint ? 2 : kind == .closeSubpath ? 0 : 1
                    out.append(CGFloat(kind.rawValue))
                    for index in 0..<count { out += [element.pointee.points[index].x, element.pointee.points[index].y] }
                }
                return out
            }
            let drawn = parts(one), wanted = parts(other)
            return !drawn.isEmpty && drawn.count == wanted.count && zip(drawn, wanted).allSatisfy { abs($0 - $1) < 0.001 }
        }
        #expect(same("M10 10h20v-5l-5-5zm1 1 2,3", "M10,10L30,10L30,5L25,0ZM11,11L13,14"))
        #expect(same("M0 0c1 2 3 4 5 6s7 8 9 10", "M0 0C1 2 3 4 5 6C7 8 12 14 14 16"))
        #expect(same("M0 0q1.5.5 4 0t4 0", "M0 0Q1.5 .5 4 0Q6.5 -.5 8 0"))
        #expect(same("M1e1-2.5H3V4", "M10 -2.5L3 -2.5L3 4"))
    }

    /// What of an outline is in its box is drawn the way up it is on the page.
    @Test func anOutlineIsTheWayUpThePageHasIt() throws {
        let shape = IconOutline(path: "M0 0h1v1h-1z", scale: CGSize(width: 4, height: 2), origin: CGPoint(x: 0, y: 1))
        let image = try #require(GlyphAtlas.draw(shape, CGSize(width: 8, height: 8), 1)), data = try #require(image.dataProvider?.data as Data?)
        let filled = (0..<8).map { row in String((0..<8).map { data[row * image.bytesPerRow + $0 * 4 + 3] > 127 ? "#" : "." }) }
        #expect(filled == ["........", "####....", "####....", "........", "........", "........", "........", "........"])
    }
}
#endif
