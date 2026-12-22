@testable import CmuxMetalTranscriptCore
import Foundation
import Testing

/// The page's heights where runs of blocks show in boxes of their own height, against the page written out one point
/// row at a time: every edit and scroll must leave both saying the same thing.
@Suite("Page heights")
struct PageHeightsTests {
    /// One point row of the page: the block there, and which of its rows it is.
    struct Row: Equatable { var block: Int, within: Int }

    struct Page {
        var heights: [Int] = []
        /// Each call's lines, and the runs of calls around them.
        var lines: [ScrollBox] = [], runs: [ScrollBox] = []
        /// Each call's first block.
        var starts: [Int] = []

        func rows(_ offset: (String) -> Double?) -> [Row] {
            let plain = heights.indices.flatMap { block in (0..<heights[block]).map { Row(block: block, within: $0) } }
            return [lines, runs].reduce(plain) { rows, boxes in
                var out: [Row] = [], at = 0
                for box in boxes {
                    while at < rows.count, rows[at].block < box.blocks.lowerBound { out.append(rows[at]); at += 1 }
                    let start = at
                    while at < rows.count, rows[at].block < box.blocks.upperBound { at += 1 }
                    let head = Int(box.rule.head), foot = Int(box.rule.foot), height = Int(box.rule.height)
                    guard at - start - head - foot > height else { out += rows[start..<at]; continue }
                    let from = start + head + Int(offset(box.key) ?? 0)
                    var shown = Array(rows[from..<from + height])
                    // A section that began over the box keeps its first block at the top, up to its own end.
                    if box.rule.pins != nil, let section = box.sections.first(where: { $0.contains(rows[from].block) }) {
                        let inside = rows.indices.filter { section.contains(rows[$0].block) }
                        let block = section.lowerBound, held = min(from, inside.last! + 1 - heights[block])
                        if held > inside.first! { for index in from..<min(from + height, held + heights[block]) { shown[index - from] = Row(block: block, within: index - held) } }
                    }
                    out += rows[start..<start + head] + shown + rows[(at - foot)..<at]
                }
                return out + rows[at...]
            }
        }
    }

    struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Adds `calls` calls: some with lines, some of them next to each other in one run.
    static func grow(_ page: inout Page, calls: Int, _ random: inout Random) {
        var run: Int?
        func close(_ page: inout Page) {
            guard let start = run else { return }
            var rule = ScrollBoxRule(height: 60)
            rule.fadesAll = true
            // Every other run holds its calls' first blocks in view, as an edited-files card its files' names.
            if start % 2 == 0 { rule.pins = 12 }
            var box = ScrollBox(key: "run-\(start)", blocks: start..<page.heights.count, rule: rule)
            let starts = page.starts.filter { $0 >= start }
            box.sections = starts.indices.map { starts[$0]..<($0 + 1 < starts.count ? starts[$0 + 1] : page.heights.count) }
            page.runs.append(box)
            run = nil
        }
        for _ in 0..<calls {
            if Int.random(in: 0..<4, using: &random) == 0 { close(&page) } else if run == nil, Bool.random(using: &random) { run = page.heights.count }
            page.starts.append(page.heights.count)
            page.heights.append([0, 12, 32].randomElement(using: &random)!)
            guard Bool.random(using: &random) else { continue }
            let first = page.heights.count
            for _ in 0..<Int.random(in: 1...9, using: &random) { page.heights.append(Int.random(in: 8...20, using: &random)) }
            var rule = ScrollBoxRule(height: 40)
            rule.head = Double(Int.random(in: 0...4, using: &random))
            rule.foot = Double(Int.random(in: 0...8, using: &random))
            page.lines.append(ScrollBox(key: "line-\(first)", blocks: first..<page.heights.count, rule: rule))
        }
        close(&page)
    }

    static func fold(_ heights: inout PageHeights, _ page: Page, from: Int) {
        let from = heights.unfold(from: from)
        let boxes = [page.lines, page.runs]
        #expect(boxes.joined().allSatisfy { !($0.blocks.lowerBound < from && $0.blocks.upperBound > from) }, "a box was cut at \(from)")
        heights.fold(boxes.map { $0.filter { $0.blocks.lowerBound >= from } })
    }

    static func check(_ heights: PageHeights, _ page: Page, _ random: inout Random, _ step: Comment) {
        let rows = page.rows(heights.offset(of:))
        #expect(heights.total == Double(rows.count), step)
        guard heights.total == Double(rows.count), !rows.isEmpty else { return }
        let found = rows.indices.map { y -> Row in
            let at = heights.block(at: Double(y) + 0.5)
            return Row(block: at.index, within: Int((at.within - 0.5).rounded()))
        }
        #expect(found == rows, step)
        var tops: [Int: Int] = [:]
        for (y, row) in rows.enumerated() where row.within == 0 && tops[row.block] == nil { tops[row.block] = y }
        #expect(tops.allSatisfy { heights.top($0.key) == Double($0.value) }, step)
        let from = Int.random(in: 0..<rows.count, using: &random), to = min(rows.count, from + Int.random(in: 1...90, using: &random))
        var painted = [Row?](repeating: nil, count: to - from)
        for piece in heights.pieces(from: Double(from), to: Double(to)) {
            let top = max(from, Int(piece.top), piece.bands.map { Int($0.top) }.max() ?? 0)
            let bottom = min(to, Int(piece.top) + page.heights[piece.index], piece.bands.map { Int($0.bottom) }.min() ?? to)
            for y in top..<max(top, bottom) {
                #expect(painted[y - from] == nil, "row \(y) shows twice, \(step)")
                painted[y - from] = Row(block: piece.index, within: y - Int(piece.top))
            }
        }
        #expect(painted == rows[from..<to].map { $0 }, step)
    }

    @Test(arguments: 1...12)
    func theyAgreeWithThePageWrittenOut(seed: Int) {
        var random = Random(state: UInt64(seed)), page = Page(), heights = PageHeights()
        Self.grow(&page, calls: 20, &random)
        heights.rebuild(page.heights.map(Double.init))
        Self.fold(&heights, page, from: 0)
        Self.check(heights, page, &random, "seed \(seed), at first")
        for step in 0..<60 {
            let count = page.heights.count
            switch Int.random(in: 0..<6, using: &random) {
            case 0, 1:
                guard let box = (page.lines + page.runs).randomElement(using: &random) else { continue }
                heights.scroll(box.key, by: Double(Int.random(in: -70...70, using: &random)))
            case 2, 3:
                let block = Int.random(in: 0..<count, using: &random), before = heights.total
                let inLines = page.lines.contains { $0.blocks.contains(block) }
                page.heights[block] = inLines ? Int.random(in: 8...40, using: &random) : [0, 7, 32, 70].randomElement(using: &random)!
                let delta = heights.set(block, Double(page.heights[block]))
                #expect(before + delta == heights.total, "seed \(seed), step \(step)")
            case 4:
                Self.grow(&page, calls: 3, &random)
                for height in page.heights[count...] { heights.append(Double(height)) }
                Self.fold(&heights, page, from: count)
            default:
                // The tail is read again, cut anywhere: in a box, the box is as long as what is left of it.
                let keep = max(1, count - Int.random(in: 1...6, using: &random))
                page.heights.removeLast(count - keep)
                func cut(_ boxes: [ScrollBox]) -> [ScrollBox] {
                    boxes.filter { $0.blocks.lowerBound < keep }.map { box in
                        var cut = ScrollBox(key: box.key, blocks: box.blocks.clamped(to: 0..<keep), rule: box.rule)
                        cut.sections = box.sections.filter { $0.lowerBound < keep }.map { $0.clamped(to: 0..<keep) }
                        return cut
                    }
                }
                page.starts.removeAll { $0 >= keep }
                page.lines = cut(page.lines)
                page.runs = cut(page.runs)
                heights.removeLast(count - keep)
                Self.grow(&page, calls: 1, &random)
                for height in page.heights[keep...] { heights.append(Double(height)) }
                Self.fold(&heights, page, from: keep)
            }
            Self.check(heights, page, &random, "seed \(seed), step \(step)")
        }
    }

    static func box(lines: Int, follows: Bool = false) -> PageHeights {
        var heights = PageHeights(), rule = ScrollBoxRule(height: 100)
        rule.follows = follows
        heights.rebuild([Double](repeating: 20, count: lines + 2))
        _ = heights.unfold(from: 0)
        heights.fold([[ScrollBox(key: "box", blocks: 1..<lines + 1, rule: rule)]])
        return heights
    }

    static func row(_ heights: PageHeights, at y: Double) -> [Double] {
        let at = heights.block(at: y)
        return [Double(at.index), at.within]
    }

    /// A line over what a box shows that turns out taller moves neither the page nor the lines the reader is on.
    @Test func aTallerLineOutOfViewMovesNothing() {
        var heights = Self.box(lines: 20)
        heights.scroll("box", by: 90)
        let shown = Self.row(heights, at: 25)
        #expect(heights.set(2, 60) == 0)
        #expect(Self.row(heights, at: 25) == shown && heights.total == 140)
    }

    /// A running call's box stays at its newest line as lines come and as one turns out taller, until the reader scrolls up.
    @Test func aRunningCallStaysAtItsNewestLine() {
        var heights = Self.box(lines: 20, follows: true)
        func end() -> Int { heights.block(at: 119.5).index }
        #expect(end() == 20)
        heights.set(20, 35)
        #expect(Self.row(heights, at: 119.5) == [20, 34.5])
        func grow(to lines: Int) {
            var rule = ScrollBoxRule(height: 100)
            rule.follows = true
            heights.rebuild(heights.heights + [20])
            _ = heights.unfold(from: 0)
            heights.fold([[ScrollBox(key: "box", blocks: 1..<lines + 1, rule: rule)]])
        }
        grow(to: 21)
        #expect(end() == 21)
        heights.scroll("box", by: -50)
        let shown = Self.row(heights, at: 25)
        grow(to: 22)
        #expect(Self.row(heights, at: 25) == shown)
    }
}
