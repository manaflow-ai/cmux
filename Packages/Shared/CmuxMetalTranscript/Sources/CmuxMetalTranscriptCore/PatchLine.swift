import Foundation

/// What a line of a patch is, read in order as the page's diff renderer reads it (`@pierre/diffs`, `processFile`): a hunk's
/// counts say which lines are its code, so a removed `-- note` is not taken for a file's `---` line. A diff line's block
/// keeps it (``Block/patch``), as a block is laid out with only its own line.
public struct PatchLine: Equatable, Sendable {
    public enum Kind: UInt16, Sendable {
        /// A line of a hunk; `number` is the one shown beside it: the old file's for a removed line, 0 for none.
        case code
        /// A hunk's `@@` line; `number` is how many lines of the file it skips.
        case hunk
        /// A line that names the file; `number` is 1 on the first of an edit whose lines follow another's.
        case file
        /// The last of them for an edit that changes no line.
        case empty
    }

    public var kind: Kind
    /// Which of the patch's edits it is in. Each names its file again and counts its hunks from the file's start.
    public var edit: Int
    public var number: Int

    static let mostEdits = 0x3FFF
    var meta: UInt16 { kind.rawValue | UInt16(min(edit, Self.mostEdits)) << 2 }

    /// Hands `each` every line of `text` in order, until it returns false.
    public static func read(_ text: UnsafeBufferPointer<UInt8>, _ each: (Range<Int>, PatchLine) -> Bool) {
        var edit = 0, begun = false, hunks = false
        // The next line of each file, and how many the hunk still has; the last of the new file the hunks reached.
        var old = 0, new = 0, oldLeft = 0, newLeft = 0, reached = 0
        /// A new edit's first line. Whether the one before it had lines.
        func begins() -> Int {
            let after = begun && hunks ? 1 : 0
            if begun { edit += 1 }
            (begun, hunks, reached, oldLeft, newLeft) = (true, false, 0, 0, 0)
            return after
        }
        func has(_ prefix: StaticString, at start: Int, _ end: Int) -> Bool {
            prefix.withUTF8Buffer { prefix in end - start >= prefix.count && zip(prefix, text[start..<end]).allSatisfy { $0 == $1 } }
        }
        var start = 0
        while start < text.count {
            let end = BlockScanner.lineEnd(text, from: start), mark = end > start ? text[start] : UInt8(ascii: " ")
            var line = PatchLine(kind: .code, edit: edit, number: 0)
            if oldLeft > 0 || newLeft > 0, mark != UInt8(ascii: "@"), mark != UInt8(ascii: "\\") {
                line.number = mark == UInt8(ascii: "-") ? old : new
                if mark != UInt8(ascii: "+") { old += 1; oldLeft -= 1 }
                if mark != UInt8(ascii: "-") { new += 1; newLeft -= 1 }
            } else if has("@@", at: start, end) {
                line.kind = .hunk
                (begun, hunks) = (true, true)
                if let range = ranges(text, start..<end) {
                    line.number = max(0, range.new - 1 - reached)
                    (old, oldLeft, new, newLeft) = (range.old, range.oldCount, range.new, range.newCount)
                    reached = range.new + range.newCount - 1
                } else {
                    (oldLeft, newLeft) = (0, 0)
                }
            } else if has("diff --git ", at: start, end) {
                line = PatchLine(kind: .file, edit: edit, number: begins())
                line.edit = edit
            } else if has("--- ", at: start, end), !begun || hunks {
                line = PatchLine(kind: .file, edit: edit, number: begins())
                line.edit = edit
            } else if !hunks, has("--- ", at: start, end) || has("+++ ", at: start, end) {
                line.kind = mark == UInt8(ascii: "+") && !has("@@", at: min(end + 1, text.count), text.count) ? .empty : .file
            } else if mark == UInt8(ascii: "\\") || begun && !hunks {
                line.kind = .file
            }
            guard each(start..<end, line) else { return }
            start = end + 1
        }
    }

    /// A hunk line's `-old,count +new,count` (a count left out is 1).
    private static func ranges(_ text: UnsafeBufferPointer<UInt8>, _ line: Range<Int>) -> (old: Int, oldCount: Int, new: Int, newCount: Int)? {
        var at = line.lowerBound + 2
        func number() -> Int? {
            let start = at
            var value = 0
            while at < line.upperBound, (48...57).contains(text[at]), at - start < 9 { value = value * 10 + Int(text[at]) - 48; at += 1 }
            return at > start ? value : nil
        }
        func range(_ mark: UInt8) -> (Int, Int)? {
            guard at + 1 < line.upperBound, text[at] == 32, text[at + 1] == mark else { return nil }
            at += 2
            guard let start = number() else { return nil }
            guard at < line.upperBound, text[at] == UInt8(ascii: ",") else { return (start, 1) }
            at += 1
            return number().map { (start, $0) }
        }
        guard let old = range(UInt8(ascii: "-")), let new = range(UInt8(ascii: "+")) else { return nil }
        return (old.0, old.1, new.0, new.1)
    }
}

extension Block {
    /// A diff line's place in its patch.
    public var patch: PatchLine? {
        guard kind == .diffLine, let line = PatchLine.Kind(rawValue: meta & 3) else { return nil }
        return PatchLine(kind: line, edit: Int(meta >> 2), number: Int(extra))
    }

    /// Whether the block is a line of code or a diff even when it is blank: other blocks with no text are not copied.
    var isLine: Bool { kind == .codeLine || patch?.kind == .code }
}
