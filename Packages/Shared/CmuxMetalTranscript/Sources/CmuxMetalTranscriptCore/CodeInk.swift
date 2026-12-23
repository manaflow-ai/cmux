import Foundation

/// The colours of a code card's or a patch's lines, from a host that reads each language by its own grammar. Only colours and
/// the code face's weight and slant come of it, so an item is as tall with them as without.
public struct CodeInk: Sendable, Equatable {
    public struct Run: Sendable, Equatable {
        /// Bytes.
        public var length: Int32
        /// Which of the host's colours, from 1; 0: the code's own.
        public var color: UInt8
        public var bold: Bool, italic: Bool
    }

    private struct Line: Sendable, Equatable { var start: Int32, first: Int32 }
    private var runs: [Run] = []
    private var lines: [Line] = []

    /// All of it in the code's own colour.
    public init() {}

    /// `code`: line by line, how many runs a line has, then each one's length in UTF-16 units and its style (the colour, + 32
    /// italic, + 64 bold); with none at all, everything is in the code's own colour. `lines`: where those lines are in `text`,
    /// each read from `mark` bytes in. nil: it does not read as that.
    public init?(_ code: [Int], lines: [Range<Int>], after mark: Int = 0, of text: [UInt8]) {
        var at = 0
        for line in lines where at < code.count {
            let count = code[at]
            at += 1
            guard count >= 0, count <= (code.count - at) / 2 else { return nil }
            guard count > 0 else { continue }
            self.lines.append(Line(start: Int32(line.lowerBound), first: Int32(runs.count)))
            var byte = min(line.lowerBound + mark, line.upperBound)
            for _ in 0..<count {
                let (units, style) = (code[at], code[at + 1])
                at += 2
                guard units >= 0, (0..<128).contains(style) else { return nil }
                let end = Self.end(of: units, from: byte, before: line.upperBound, in: text)
                runs.append(Run(length: Int32(end - byte), color: UInt8(style & 31), bold: style & 64 != 0, italic: style & 32 != 0))
                byte = end
            }
        }
    }

    /// Where `units` UTF-16 units from `start` on end.
    private static func end(of units: Int, from start: Int, before end: Int, in text: [UInt8]) -> Int {
        var left = units, at = start
        while left > 0, at < end {
            let lead = text[at]
            at += lead < 0x80 ? 1 : lead < 0xE0 ? 2 : lead < 0xF0 ? 3 : 4
            left -= lead < 0xF0 ? 1 : 2
        }
        return min(at, end)
    }

    /// The runs of the line that starts at `start`; what is past them is in the code's own colour.
    public func line(at start: Int) -> ArraySlice<Run> {
        var low = 0, high = lines.count
        while low < high {
            let middle = (low + high) / 2
            if lines[middle].start < start { low = middle + 1 } else { high = middle }
        }
        guard low < lines.count, lines[low].start == start else { return [] }
        return runs[Int(lines[low].first)..<(low + 1 < lines.count ? Int(lines[low + 1].first) : runs.count)]
    }
}

extension TranscriptDocument {
    /// Colours the code card at `place` of item `index` (``RichCode/place``), or its patch (nil). It is laid out again when it
    /// is next drawn, as tall as it was.
    public func setInk(_ ink: CodeInk, item index: Int, card place: String?) {
        guard items.indices.contains(index) else { return }
        var card: Int32?
        if let place {
            guard let leaf = items[index].leaves?.firstIndex(where: { $0.code?.place == place }),
                  var code = items[index].leaves?[leaf].code, code.ink != ink else { return }
            code.ink = ink
            items[index].leaves?[leaf].kind = .code(code)
            card = Int32(leaf)
        } else {
            guard items[index].kind == .diff, items[index].ink != ink else { return }
            items[index].ink = ink
        }
        // A layout under way read the colours before these.
        revisions[Int32(index), default: 0] &+= 1
        for block in itemRange(ofItem: index) where card == nil || blocks[block].extra == card { cache[block] = nil }
    }

    /// The colours of the line `block` is; nil: none were given, so the presenter reads it itself.
    func ink(of block: Block, in item: TranscriptItem) -> ArraySlice<CodeInk.Run>? {
        switch block.kind {
        case .diffLine, .toolLine: return item.ink?.line(at: Int(block.start))
        case .codeLine:
            guard let leaf = item.leaf(of: block), let ink = leaf.code?.ink else { return nil }
            return ink.line(at: Int(block.start) - leaf.start)
        default: return nil
        }
    }
}

public extension RichLeaf {
    /// The code card it is.
    var code: RichCode? { if case .code(let code) = kind { code } else { nil } }
}
