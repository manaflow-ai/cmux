public import CmuxNextDaemon
import Foundation

/// `@name` mentions in typed text, as text runs naming the participant
/// (plans/cmux-next/home.md section 5: mentions wake agents).
public nonisolated enum HomeMentions {
    public static func runs(in text: String, participants: [ConversationParticipant]) -> [ConversationTextRun] {
        guard !participants.isEmpty, !text.isEmpty else { return [] }
        // Fast scan: most messages contain no `@` at all; also detect pure-ASCII text in the same pass.
        var copy = text
        let scan: (hasAt: Bool, isASCII: Bool) = copy.withUTF8 { buf in
            var hasAt = false
            var ascii = true
            for i in 0..<buf.count {
                let b = buf[i]
                if b == 0x40 { hasAt = true }
                if b >= 0x80 { ascii = false }
            }
            return (hasAt, ascii)
        }
        guard scan.hasAt else { return [] }

        if scan.isASCII, participantsAreASCII(participants) {
            return asciiRuns(in: &copy, participants: participants)
        }
        return unicodeRuns(in: text, participants: participants)
    }

    private static func participantsAreASCII(_ participants: [ConversationParticipant]) -> Bool {
        for participant in participants {
            for b in participant.displayName.utf8 where b >= 0x80 { return false }
        }
        return true
    }

    private static func asciiRuns(in text: inout String, participants: [ConversationParticipant]) -> [ConversationTextRun] {
        // Pack all lowercased participant names into one contiguous byte arena (1 allocation instead of N).
        var totalBytes = 0
        for p in participants { totalBytes += p.displayName.utf8.count }
        guard totalBytes > 0 else { return [] }
        var arena: [UInt8] = []
        arena.reserveCapacity(totalBytes)
        var entries: [(participantIndex: Int, offset: Int, length: Int, firstByte: UInt8)] = []
        entries.reserveCapacity(participants.count)
        for idx in participants.indices {
            let name = participants[idx].displayName
            guard !name.isEmpty else { continue }
            let start = arena.count
            for b in name.utf8 { arena.append(asciiLower(b)) }
            let len = arena.count - start
            entries.append((idx, start, len, arena[start]))
        }
        guard !entries.isEmpty else { return [] }
        if entries.count > 1 {
            entries.sort { $0.length > $1.length }
        }
        return arena.withUnsafeBufferPointer { arenaBuf in
            text.withUTF8 { buf in
                let count = buf.count
                var runs: [ConversationTextRun] = []
                var index = 0
                while index < count {
                    guard buf[index] == 0x40, index == 0 || isASCIIBoundary(buf[index - 1]) else {
                        index += 1
                        continue
                    }
                    let start = index + 1
                    guard start < count else { break }
                    let remaining = count - start
                    let firstChar = asciiLower(buf[start])
                    var matchedIdx = -1
                    var matchedLen = 0
                    for entry in entries {
                        guard entry.firstByte == firstChar, entry.length <= remaining else { continue }
                        var ok = true
                        var j = 1
                        while j < entry.length {
                            if asciiLower(buf[start + j]) != arenaBuf[entry.offset + j] {
                                ok = false
                                break
                            }
                            j += 1
                        }
                        if ok {
                            matchedIdx = entry.participantIndex
                            matchedLen = entry.length
                            break
                        }
                    }
                    if matchedIdx >= 0 {
                        let end = start + matchedLen
                        if end == count || isASCIIBoundary(buf[end]) {
                            runs.append(ConversationTextRun(start: index, length: end - index, mention: participants[matchedIdx].id))
                            index = end
                            continue
                        }
                    }
                    index += 1
                }
                return runs
            }
        }
    }

    private static func unicodeRuns(in text: String, participants: [ConversationParticipant]) -> [ConversationTextRun] {
        let utf16 = Array(text.utf16)
        // Lowercase and sort longest-first once, then compare each `@` against a window as
        // long as the longest name (plus slack for case mappings that change length):
        // first prefix match is the longest match with zero per-`@` array allocation.
        let names = participants.map { ($0, $0.displayName.lowercased()) }.filter { !$0.1.isEmpty }
            .sorted { $0.1.utf16.count > $1.1.utf16.count }
        guard let longest = names.first?.1.utf16.count else { return [] }
        let window = longest + 8
        var runs: [ConversationTextRun] = []
        var index = 0
        while index < utf16.count {
            defer { index += 1 }
            guard utf16[index] == UInt16(UInt8(ascii: "@")), index == 0 || isBoundary(utf16[index - 1]) else { continue }
            let upper = min(utf16.count, index + 1 + window)
            let rest = String(decoding: utf16[(index + 1)..<upper], as: UTF16.self).lowercased()
            let match = names.first { rest.hasPrefix($0.1) }
            guard let (participant, name) = match else { continue }
            let end = index + 1 + name.utf16.count
            guard end <= utf16.count, end == utf16.count || isBoundary(utf16[end]) else { continue }
            runs.append(ConversationTextRun(start: index, length: end - index, mention: participant.id))
            index = end - 1
        }
        return runs
    }

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
    }

    @inline(__always)
    private static func isASCIIBoundary(_ b: UInt8) -> Bool {
        let isAlphaNum = (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
        return !isAlphaNum && b != 0x5F
    }

    private static func isBoundary(_ unit: UInt16) -> Bool {
        if unit < 0x80 { return isASCIIBoundary(UInt8(truncatingIfNeeded: unit)) }
        guard let scalar = Unicode.Scalar(unit) else { return true }
        return !CharacterSet.alphanumerics.contains(scalar) && scalar != "_"
    }
}
