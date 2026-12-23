import CoreGraphics
import CoreText
import Foundation

/// How far Shift and an arrow key move the end of a selection, as Chromium moves it on a Mac.
public enum TranscriptSelectionStep: Sendable {
    /// An arrow to the side: alone, with Option, with Command.
    case character, word, lineEdge
    /// Up or down: alone, with Option, with Command.
    case line, paragraph, end
}

extension TranscriptDocument {
    /// The place one `step` from `position`, `forward` or back: the transcript's edge when it has no more that way. `x`: where
    /// steps by line keep to across lines of other lengths; it is set by the first of them.
    public func moved(_ position: TranscriptPosition, by step: TranscriptSelectionStep, forward: Bool, x: inout CGFloat?) -> TranscriptPosition {
        guard blockCount > 0 else { return position }
        let block = min(max(0, position.block), blockCount - 1), text = displayText(block) as NSString
        let at = TranscriptPosition(block: block, index: min(max(0, position.index), text.length))
        if step != .line { x = nil }
        switch step {
        case .character: return pastEquation(character(from: at, in: text, forward: forward), forward: forward)
        case .word: return pastEquation(word(from: at, in: text, forward: forward), forward: forward)
        case .lineEdge: return lineEdge(from: at, in: text, forward: forward)
        case .line: return line(from: at, forward: forward, x: &x)
        case .paragraph:
            let edge = forward ? text.length : 0
            if at.index != edge { return TranscriptPosition(block: block, index: edge) }
            guard let next = words(beside: block, forward: forward) else { return at }
            return TranscriptPosition(block: next, index: forward ? length(next) : 0)
        case .end:
            let last = words(beside: forward ? blockCount : -1, forward: !forward) ?? block
            return TranscriptPosition(block: last, index: forward ? length(last) : 0)
        }
    }

    private func length(_ block: Int) -> Int { (displayText(block) as NSString).length }

    /// The nearest block over or under `block` with words to select, or a blank line of code.
    private func words(beside block: Int, forward: Bool) -> Int? {
        var next = block + (forward ? 1 : -1)
        while (0..<blockCount).contains(next) {
            if blocks[next].isLine || length(next) > 0 { return next }
            next += forward ? 1 : -1
        }
        return nil
    }

    private func character(from at: TranscriptPosition, in text: NSString, forward: Bool) -> TranscriptPosition {
        var index = at.index
        while forward ? index < text.length : index > 0 {
            let passed = text.rangeOfComposedCharacterSequence(at: forward ? index : index - 1)
            index = forward ? NSMaxRange(passed) : passed.location
            // An icon, or the room beside inline code, is no character to stop at.
            if text.character(at: passed.location) != InlineRoom.unit { return TranscriptPosition(block: at.block, index: index) }
        }
        guard let next = words(beside: at.block, forward: forward) else { return TranscriptPosition(block: at.block, index: index) }
        return TranscriptPosition(block: next, index: forward ? 0 : length(next))
    }

    /// The end of the word ahead, or the start of the one behind.
    private func word(from at: TranscriptPosition, in text: NSString, forward: Bool) -> TranscriptPosition {
        var index = at.index
        while forward ? index < text.length : index > 0 {
            let token = Self.wordRange(in: text, at: forward ? index : index - 1, stops: presenter.stopsEndWords)
            let isWord = text.substring(with: token).unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
            index = forward ? max(index + 1, NSMaxRange(token)) : min(index - 1, token.location)
            if isWord { return TranscriptPosition(block: at.block, index: index) }
        }
        if index != at.index { return TranscriptPosition(block: at.block, index: index) }
        guard let next = words(beside: at.block, forward: forward) else { return at }
        let there = displayText(next) as NSString
        return there.length == 0 ? TranscriptPosition(block: next, index: 0)
            : word(from: TranscriptPosition(block: next, index: forward ? 0 : there.length), in: there, forward: forward)
    }

    private func lineEdge(from at: TranscriptPosition, in text: NSString, forward: Bool) -> TranscriptPosition {
        guard let line = laidBlock(at.block).block.line(of: at.index) else { return at }
        var edge = forward ? NSMaxRange(line.range) : line.range.location
        // Before the space a wrapped line ends in: past it is the next line's start.
        if forward, edge < text.length { while edge > line.range.location, [0x20, 0x0A].contains(text.character(at: edge - 1)) { edge -= 1 } }
        return TranscriptPosition(block: at.block, index: forward ? max(at.index, edge) : edge)
    }

    private func line(from at: TranscriptPosition, forward: Bool, x: inout CGFloat?) -> TranscriptPosition {
        let laid = laidBlock(at.block).block, line = laid.line(of: at.index)
        let column = x ?? line.map { $0.origin.x + CTLineGetOffsetForStringIndex($0.line, at.index, nil) } ?? 0
        x = column
        // The lines of one row (a table's cells) stand side by side.
        let beside = line.flatMap { line in
            forward ? laid.lines.filter { $0.top >= line.bottom - 0.5 }.min { $0.top < $1.top }
                : laid.lines.filter { $0.bottom <= line.top + 0.5 }.max { $0.top < $1.top }
        }
        if let beside {
            return TranscriptPosition(block: at.block, index: laid.index(at: CGPoint(x: column, y: (beside.top + beside.bottom) / 2)))
        }
        guard let next = words(beside: at.block, forward: forward) else { return TranscriptPosition(block: at.block, index: forward ? length(at.block) : 0) }
        let there = laidBlock(next).block
        guard let edge = forward ? there.lines.first : there.lines.last else { return TranscriptPosition(block: next, index: 0) }
        return TranscriptPosition(block: next, index: there.index(at: CGPoint(x: column, y: (edge.top + edge.bottom) / 2)))
    }
}

extension LaidBlock {
    /// The line that holds the caret at `index`.
    public func line(of index: Int) -> LaidLine? {
        lines.last { $0.range.location <= index && index <= NSMaxRange($0.range) } ?? lines.last
    }
}
