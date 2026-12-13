public import Foundation

/// Removes what a display-only mirror's emulator writes toward the PTY on its
/// own behalf, keeping what the user typed.
///
/// A mirror (a viewing Mac's projection of another Mac's terminal) parses the
/// source terminal's output, so its Ghostty answers every query in that
/// stream and reports its own focus changes. The source terminal already
/// answered those queries and owns focus; forwarding the mirror's copies typed
/// stray text into the running program.
///
/// Dropped: device attributes (`CSI … c`), status reports (`CSI … n`), cursor
/// reports (`CSI row ; col R`, `CSI ? … R`), mode reports (`CSI … $ y`),
/// window reports (`CSI … t`), Kitty keyboard flags (`CSI ? … u`), focus
/// reports (`CSI I`, `CSI O`), and recognized emulator OSC, DCS and APC
/// replies. Keys, pastes and mouse reports pass through; Ghostty sends a
/// modified F3 as `CSI 13 ; m ~`, so no key it encodes looks like a cursor
/// report. User control strings that are not recognized replies pass through.
public struct TerminalMirrorReplyFilter: Sendable {
    private static let escape: UInt8 = 0x1B
    private static let csi: UInt8 = 0x9B
    private static let osc: UInt8 = 0x9D
    private static let dcs: UInt8 = 0x90
    private static let apc: UInt8 = 0x9F
    private static let pasteStart = Array("200".utf8)
    private static let pasteEndMarker = Array("\u{1B}[201~".utf8)

    private var pending = Data()

    public init() {}

    public var hasPendingInput: Bool {
        !pending.isEmpty
    }

    /// Removes recognized emulator replies while retaining a partial sequence
    /// for the next Ghostty I/O callback.
    public mutating func append(_ input: Data) -> Data {
        pending.append(input)
        return consumePending()
    }

    /// Flushes an incomplete sequence as user input when the mirror closes.
    public mutating func flush() -> Data {
        defer { pending.removeAll(keepingCapacity: true) }
        return pending
    }

    /// Discards an incomplete sequence when the mirror is detached or reset.
    public mutating func discard() {
        pending.removeAll(keepingCapacity: true)
    }

    private mutating func consumePending() -> Data {
        let bytes = [UInt8](pending)
        var output = Data()
        output.reserveCapacity(bytes.count)
        var index = 0

        parseLoop: while index < bytes.count {
            if let utf8Length = Self.utf8SequenceLength(for: bytes[index]) {
                guard index + utf8Length <= bytes.count else { break }
                let sequenceEnd = index + utf8Length
                guard bytes[(index + 1)..<sequenceEnd].allSatisfy(Self.isUTF8Continuation) else {
                    output.append(bytes[index])
                    index += 1
                    continue
                }
                output.append(contentsOf: bytes[index..<sequenceEnd])
                index = sequenceEnd
                continue
            }
            guard bytes[index] == Self.escape || Self.isC1Introducer(bytes[index]) else {
                output.append(bytes[index])
                index += 1
                continue
            }

            if bytes[index] == Self.escape {
                guard index + 1 < bytes.count else { break }
                switch bytes[index + 1] {
                case UInt8(ascii: "["):
                    guard let end = Self.consumeCSI(bytes, from: index + 2, output: &output, start: index) else {
                        break parseLoop
                    }
                    index = end
                case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "_"):
                    guard let end = Self.consumeString(bytes, from: index + 2, output: &output, start: index, introducer: bytes[index + 1]) else {
                        break parseLoop
                    }
                    index = end
                default:
                    output.append(bytes[index])
                    index += 1
                }
            } else if bytes[index] == Self.csi {
                guard let end = Self.consumeCSI(bytes, from: index + 1, output: &output, start: index) else {
                    break
                }
                index = end
            } else {
                guard let end = Self.consumeString(bytes, from: index + 1, output: &output, start: index, introducer: bytes[index]) else {
                    break
                }
                index = end
            }
        }

        pending = index < bytes.count ? Data(bytes[index...]) : Data()
        return output
    }

    private static func consumeCSI(_ bytes: [UInt8], from bodyStart: Int, output: inout Data, start: Int) -> Int? {
        guard let final = csiFinalIndex(bytes, from: bodyStart) else {
            return nil
        }
        if bytes[bodyStart..<final].elementsEqual(pasteStart), bytes[final] == UInt8(ascii: "~") {
            guard let end = pasteEnd(bytes, from: final + 1) else { return nil }
            output.append(contentsOf: bytes[start..<end])
            return end
        }
        if !isReplyCSI(final: bytes[final], body: bytes[bodyStart..<final]) {
            output.append(contentsOf: bytes[start...final])
        }
        return final + 1
    }

    private static func consumeString(
        _ bytes: [UInt8],
        from bodyStart: Int,
        output: inout Data,
        start: Int,
        introducer: UInt8
    ) -> Int? {
        guard stringKind(bytes, from: bodyStart, introducer: introducer) != nil else {
            guard couldBeStringKind(bytes, from: bodyStart, introducer: introducer) else {
                output.append(bytes[start])
                return start + 1
            }
            return nil
        }
        guard let end = stringEnd(bytes, from: bodyStart) else { return nil }
        return end
    }

    private enum StringKind {
        case osc10, osc11, xtversion, decrqss, kittyGraphics
    }

    private static func stringKind(_ bytes: [UInt8], from start: Int, introducer: UInt8) -> StringKind? {
        switch introducer {
        case UInt8(ascii: "]"), osc:
            if hasPrefix(bytes, from: start, pattern: Array("10;".utf8)) { return .osc10 }
            if hasPrefix(bytes, from: start, pattern: Array("11;".utf8)) { return .osc11 }
        case UInt8(ascii: "P"), dcs:
            if hasPrefix(bytes, from: start, pattern: Array(">|".utf8)) { return .xtversion }
            if hasPrefix(bytes, from: start, pattern: Array("1$r".utf8)) { return .decrqss }
        case UInt8(ascii: "_"), apc:
            if hasPrefix(bytes, from: start, pattern: Array("G".utf8)) { return .kittyGraphics }
        default:
            break
        }
        return nil
    }

    private static func couldBeStringKind(_ bytes: [UInt8], from start: Int, introducer: UInt8) -> Bool {
        let patterns: [[UInt8]]
        switch introducer {
        case UInt8(ascii: "]"), osc:
            patterns = [Array("10;".utf8), Array("11;".utf8)]
        case UInt8(ascii: "P"), dcs:
            patterns = [Array(">|".utf8), Array("1$r".utf8)]
        case UInt8(ascii: "_"), apc:
            patterns = [Array("G".utf8)]
        default:
            patterns = []
        }
        let available = bytes.count - start
        return patterns.contains { pattern in
            let count = min(available, pattern.count)
            return bytes[start..<(start + count)].elementsEqual(pattern[..<count])
        }
    }

    private static func hasPrefix(_ bytes: [UInt8], from start: Int, pattern: [UInt8]) -> Bool {
        guard bytes.count - start >= pattern.count else { return false }
        return bytes[start..<(start + pattern.count)].elementsEqual(pattern)
    }

    private static func isReplyCSI(final: UInt8, body: ArraySlice<UInt8>) -> Bool {
        switch final {
        case UInt8(ascii: "c"), UInt8(ascii: "n"), UInt8(ascii: "t"):
            return true
        case UInt8(ascii: "R"):
            // An unmodified F3 (`CSI R`) has no body.
            return !body.isEmpty
        case UInt8(ascii: "y"):
            return body.last == UInt8(ascii: "$")
        case UInt8(ascii: "u"):
            // Kitty key events never start with `?`; the flags report does.
            return body.first == UInt8(ascii: "?")
        case UInt8(ascii: "I"), UInt8(ascii: "O"):
            return body.isEmpty
        default:
            return false
        }
    }

    /// Index of the CSI final byte, or nil when the sequence is incomplete or
    /// malformed.
    private static func csiFinalIndex(_ bytes: [UInt8], from start: Int) -> Int? {
        var cursor = start
        while cursor < bytes.count {
            let byte = bytes[cursor]
            if (0x40...0x7E).contains(byte) { return cursor }
            guard (0x20...0x3F).contains(byte) else { return nil }
            cursor += 1
        }
        return nil
    }

    private static func isC1Introducer(_ byte: UInt8) -> Bool {
        byte == csi || byte == osc || byte == dcs || byte == apc
    }

    private static func utf8SequenceLength(for byte: UInt8) -> Int? {
        switch byte {
        case 0xC2...0xDF:
            return 2
        case 0xE0...0xEF:
            return 3
        case 0xF0...0xF4:
            return 4
        default:
            return nil
        }
    }

    private static func isUTF8Continuation(_ byte: UInt8) -> Bool {
        (0x80...0xBF).contains(byte)
    }

    private static func pasteEnd(_ bytes: [UInt8], from start: Int) -> Int? {
        var cursor = start
        while cursor + pasteEndMarker.count <= bytes.count {
            if bytes[cursor..<(cursor + pasteEndMarker.count)].elementsEqual(pasteEndMarker) {
                return cursor + pasteEndMarker.count
            }
            cursor += 1
        }
        return nil
    }

    /// Index just past the OSC/DCS/APC terminator (BEL or ESC \\), or nil when
    /// the string is unterminated.
    private static func stringEnd(_ bytes: [UInt8], from start: Int) -> Int? {
        var cursor = start
        while cursor < bytes.count {
            if bytes[cursor] == 0x07 { return cursor + 1 }
            if bytes[cursor] == Self.escape, cursor + 1 < bytes.count, bytes[cursor + 1] == UInt8(ascii: "\\") {
                return cursor + 2
            }
            cursor += 1
        }
        return nil
    }
}

extension Data {
    /// These emulator-written bytes without the mirror's own replies.
    public var removingTerminalMirrorReplies: Data {
        var filter = TerminalMirrorReplyFilter()
        var output = filter.append(self)
        output.append(filter.flush())
        return output
    }
}
