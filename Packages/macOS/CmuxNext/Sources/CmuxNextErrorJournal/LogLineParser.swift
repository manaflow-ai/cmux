import Foundation

/// Finds problems in log text: `tracing` lines (`<time>  WARN target: message`), any line with a
/// `WARN`/`WARNING`/`ERROR`/`FATAL` level word, and Rust panics.
struct LogLineParser {
    let source: String
    let file: String

    // Constant patterns (ErrorJournalTests); were one ever to fail to compile, its rule finds
    // nothing rather than crash the journal.
    private static let ansi = try? NSRegularExpression(pattern: #"\x1b\[[0-9;]*[A-Za-z]"#)
    private static let level = try? NSRegularExpression(pattern: #"\b(WARN|WARNING|ERROR|FATAL|CRITICAL)\b"#)
    private static let panic = try? NSRegularExpression(pattern: #"panicked at ([^\s:]+:\d+)(?::\d+)?:?\s*(.*)$"#)
    private static let timestamp = try? NSRegularExpression(pattern: #"^\s*(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z)"#)

    private static let fractionalISO8601 = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let plainISO8601 = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    func events(in text: String) -> [ErrorEvent] {
        var events: [ErrorEvent] = []
        var cursor = text.utf8.startIndex
        var atEnd = false

        while let rawLine = Self.nextLine(in: text, cursor: &cursor, atEnd: &atEnd) {
            let cleanedSub: Substring
            var ownedLine: String?
            if rawLine.utf8.contains(0x1B) {
                let stripped = Self.stripANSI(rawLine)
                ownedLine = stripped
                cleanedSub = stripped[...]
            } else {
                cleanedSub = rawLine
            }

            let mayPanic = Self.utf8Contains(cleanedSub.utf8, "panicked at ")
            let mayLevel = Self.mayContainLevel(cleanedSub.utf8)
            guard mayPanic || mayLevel else { continue }

            let line = ownedLine ?? String(cleanedSub)
            let range = NSRange(line.startIndex..., in: line)
            if mayPanic,
               let match = Self.panic?.firstMatch(in: line, range: range),
               let frameRange = Range(match.range(at: 1), in: line),
               let restRange = Range(match.range(at: 2), in: line) {
                let date = Self.date(in: line, range: range) ?? Date()
                var message = String(line[restRange]).trimmingCharacters(in: .whitespaces)
                if message.isEmpty, let continuation = Self.nextLine(in: text, cursor: &cursor, atEnd: &atEnd) {
                    let stripped = continuation.utf8.contains(0x1B) ? Self.stripANSI(continuation) : String(continuation)
                    message = stripped.trimmingCharacters(in: .whitespaces)
                }
                events.append(ErrorEvent(source: source, level: .fault, message: "panic: \(message)",
                                         topFrame: String(line[frameRange]), context: ["file": file], date: date))
                continue
            }
            guard mayLevel,
                  let match = Self.level?.firstMatch(in: line, range: range),
                  let levelRange = Range(match.range(at: 1), in: line) else { continue }
            let date = Self.date(in: line, range: range) ?? Date()
            let word = line[levelRange]
            let level: ErrorLevel = switch word {
            case "WARN", "WARNING": .warning
            case "ERROR": .error
            default: .fault
            }
            let message = line[levelRange.upperBound...].trimmingCharacters(in: Self.messageTrimSet)
            events.append(ErrorEvent(source: source, level: level, message: message.isEmpty ? line : message,
                                     context: ["file": file], date: date))
        }
        return events
    }

    private static let messageTrimSet = CharacterSet(charactersIn: " :]-\t")

    private static func date(in line: String, range: NSRange) -> Date? {
        guard let match = timestamp?.firstMatch(in: line, range: range),
              let matchRange = Range(match.range(at: 1), in: line) else { return nil }
        let slice = line[matchRange]
        let value = String(slice)
        if slice.utf8.contains(UInt8(ascii: ".")), let parsed = try? fractionalISO8601.parse(value) {
            return parsed
        }
        return try? plainISO8601.parse(value)
    }

    private static func stripANSI(_ raw: Substring) -> String {
        let line = String(raw)
        return ansi?.stringByReplacingMatches(in: line, range: NSRange(line.startIndex..., in: line), withTemplate: "") ?? line
    }

    /// Scans the next `\n`-delimited line directly in UTF-8 without grapheme breaking,
    /// preserving Swift `String.split(separator: "\n", omittingEmptySubsequences: false)` semantics
    /// (including keeping `\r\n` intact as a single grapheme cluster).
    private static func nextLine(in text: String, cursor: inout String.Index, atEnd: inout Bool) -> Substring? {
        guard !atEnd else { return nil }
        let utf8 = text.utf8
        let start = cursor
        var index = start
        while index < utf8.endIndex {
            if utf8[index] == 0x0A {
                let precededByCR = index > utf8.startIndex && utf8[utf8.index(before: index)] == 0x0D
                if !precededByCR {
                    cursor = utf8.index(after: index)
                    return text[start..<index]
                }
            }
            index = utf8.index(after: index)
        }
        atEnd = true
        cursor = utf8.endIndex
        return text[start..<utf8.endIndex]
    }

    private static func mayContainLevel(_ bytes: Substring.UTF8View) -> Bool {
        utf8Contains(bytes, "WARN")
            || utf8Contains(bytes, "ERROR")
            || utf8Contains(bytes, "FATAL")
            || utf8Contains(bytes, "CRITICAL")
    }

    private static func utf8Contains(_ haystack: Substring.UTF8View, _ needle: StaticString) -> Bool {
        let needleLength = needle.utf8CodeUnitCount
        guard haystack.count >= needleLength else { return false }
        return needle.withUTF8Buffer { needleBuffer in
            let first = needleBuffer[0]
            if let hit = haystack.withContiguousStorageIfAvailable({ hayBuffer -> Bool in
                let limit = hayBuffer.count - needleLength
                var index = 0
                while index <= limit {
                    if hayBuffer[index] == first {
                        var offset = 1
                        while offset < needleLength && hayBuffer[index + offset] == needleBuffer[offset] {
                            offset += 1
                        }
                        if offset == needleLength { return true }
                    }
                    index += 1
                }
                return false
            }) {
                return hit
            }
            var index = haystack.startIndex
            let end = haystack.endIndex
            while index < end {
                if haystack[index] == first {
                    var scan = haystack.index(after: index)
                    var offset = 1
                    while offset < needleLength && scan < end && haystack[scan] == needleBuffer[offset] {
                        scan = haystack.index(after: scan)
                        offset += 1
                    }
                    if offset == needleLength { return true }
                }
                index = haystack.index(after: index)
            }
            return false
        }
    }
}
