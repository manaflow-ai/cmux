import CoreGraphics
import Foundation

/// A code card as one of its lines needs to know it.
public struct CodeFence: Sendable {
    /// The fence's tag as typed ("js", "yaml"); empty for none.
    public var tag: String
    /// Its lines, and their size in bytes.
    public var lines: Int
    public var bytes: Int
    /// The card as its host read it (an item with leaves).
    public var rich: RichCode?
}

public extension TranscriptItem {
    /// The tag, as typed, of the fence that opens at byte `offset` (``Block/extra`` of its lines).
    /// Of an item with leaves, `offset` is the card's leaf.
    func fenceTag(at offset: Int) -> String {
        guard let leaves else { return BlockScanner.fenceTag(text, at: offset) }
        guard leaves.indices.contains(offset), case .code(let code) = leaves[offset].kind else { return "" }
        return code.tag
    }
}

/// How wide the lines that scroll sideways as one box run: a code card's, a Shell card's output, an edit's. Each line is
/// a block of its own and is laid out alone, so the box's width is kept here.
struct LineRuns {
    private struct Run {
        /// How many of its lines are in `widest`. The last line never is: it still grows as text arrives.
        var counted = 0
        var widest: CGFloat = 0
        var tail: (line: Int, end: Int32, width: CGFloat)?
    }

    /// By item, then by the run's first line, counted from the item's first block.
    private var items: [Int: [Int: Run]] = [:]
    /// The most lines measured for one question; the rest of a longer run are measured by the ones after it.
    private static let budget = 16_384

    mutating func removeAll() { items.removeAll(keepingCapacity: true) }

    mutating func forget(item: Int) { items[item] = nil }

    /// The lines of `item` from its `line`th on changed.
    mutating func forget(item: Int, from line: Int) {
        guard let runs = items[item] else { return }
        for (first, run) in runs {
            if first >= line { items[item]?[first] = nil }
            else if run.counted > line - first { items[item]?[first]?.counted = line - first }
        }
    }

    /// Items `range` became `count` others: theirs go, and those of the items after them move with them.
    mutating func splice(_ range: Range<Int>, count: Int) {
        for item in range where items[item] != nil { items[item] = nil }
        let moved = count - range.count
        guard moved != 0, !items.isEmpty else { return }
        items = Dictionary(uniqueKeysWithValues: items.map { ($0 < range.lowerBound ? $0 : $0 + moved, $1) })
    }

    /// The widest of `lines`, by `width`; `end`: where the last one ends now (it tells a grown line apart).
    mutating func widest(item: Int, lines: Range<Int>, end: Int32, width: (Int) -> CGFloat) -> CGFloat {
        var run = items[item]?[lines.lowerBound] ?? Run()
        let last = lines.upperBound - 1, stop = min(lines.count - 1, run.counted + Self.budget)
        while run.counted < stop {
            run.widest = max(run.widest, width(lines.lowerBound + run.counted))
            run.counted += 1
        }
        if run.tail?.line != last || run.tail?.end != end { run.tail = (last, end, width(last)) }
        items[item, default: [:]][lines.lowerBound] = run
        return max(run.widest, run.tail?.width ?? 0)
    }
}

extension TranscriptDocument {
    /// The blocks that scroll sideways together with block `index`: the lines of its code card, of its call's output or
    /// of its edit (React has one box for each, however many hunks an edit has). Only itself: no others.
    public func lineRun(_ index: Int) -> Range<Int> {
        let block = blocks[index], item = itemRange(ofItem: Int(block.item))
        switch block.kind {
        case .codeLine, .toolLine, .diffLine: break
        default: return index..<index + 1
        }
        // A run's blocks are side by side, so its ends are found by halves (a card can have a million lines).
        func joins(_ other: Int) -> Bool {
            blocks[other].kind == block.kind && (block.kind != .codeLine || blocks[other].extra == block.extra)
        }
        var low = item.lowerBound, high = index
        while low < high {
            let middle = (low + high) / 2
            if joins(middle) { high = middle } else { low = middle + 1 }
        }
        let first = low
        low = index + 1
        high = item.upperBound
        while low < high {
            let middle = (low + high) / 2
            if joins(middle) { low = middle + 1 } else { high = middle }
        }
        return first..<low
    }

    /// How wide the widest line that scrolls with block `index` is (``TranscriptPresenter/lineWidth(_:bytes:)``).
    func runWidth(_ index: Int) -> CGFloat {
        let run = lineRun(index), item = Int(blocks[index].item), start = itemRange(ofItem: item).lowerBound
        return items[item].text.withUnsafeBufferPointer { text in
            lineRuns.widest(item: item, lines: run.lowerBound - start..<run.upperBound - start,
                            end: blocks[run.upperBound - 1].end) { line in
                let block = blocks[start + line], end = min(Int(block.end), text.count)
                return presenter.lineWidth(block, bytes: UnsafeBufferPointer(rebasing: text[min(Int(block.start), end)..<end]))
            }
        }
    }

    /// The code card block `index` is a line of.
    func fence(_ index: Int) -> CodeFence? {
        let block = blocks[index]
        guard block.kind == .codeLine else { return nil }
        let run = lineRun(index), item = items[Int(block.item)]
        var fence = CodeFence(tag: item.fenceTag(at: Int(block.extra)), lines: run.count,
                              bytes: Int(blocks[run.upperBound - 1].end) - Int(blocks[run.lowerBound].start))
        if case .code(let code) = item.leaf(of: block)?.kind { fence.rich = code }
        return fence
    }
}
