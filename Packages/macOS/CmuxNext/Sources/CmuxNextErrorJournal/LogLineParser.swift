import Foundation

/// Finds problems in log text: `tracing` lines (`<time>  WARN target: message`), any line with a
/// `WARN`/`WARNING`/`ERROR`/`FATAL` level word, and Rust panics.
struct LogLineParser {
    let source: String
    let file: String

    // Constant patterns (ErrorJournalTests); were one ever to fail to compile, its rule finds
    // nothing rather than crash the journal. Retained as Unicode/edge-case fallback.
    static let ansi = try? NSRegularExpression(pattern: #"\x1b\[[0-9;]*[A-Za-z]"#)
    static let level = try? NSRegularExpression(pattern: #"\b(WARN|WARNING|ERROR|FATAL|CRITICAL)\b"#)
    static let panic = try? NSRegularExpression(pattern: #"panicked at ([^\s:]+:\d+)(?::\d+)?:?\s*(.*)$"#)
    static let timestamp = try? NSRegularExpression(pattern: #"^\s*(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z)"#)

    static let fractionalISO8601 = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    static let plainISO8601 = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
    static let messageTrimSet = CharacterSet(charactersIn: " :]-\t")

    func events(in text: String) -> [ErrorEvent] {
        var copy = text
        let result: [ErrorEvent]? = copy.withUTF8 { bytes in
            parseEvents(bytes: bytes)
        }
        return result ?? eventsSlowPath(in: text)
    }

    // MARK: - Reference Slow Path (Parity & Fallback)

    func eventsSlowPath(in text: String) -> [ErrorEvent] {
        var events: [ErrorEvent] = []
        var cursor = text.utf8.startIndex
        var atEnd = false

        while let rawLine = Self.nextLineSlow(in: text, cursor: &cursor, atEnd: &atEnd) {
            let cleanedSub: Substring
            var ownedLine: String?
            if rawLine.utf8.contains(0x1B) {
                let stripped = Self.stripANSISlow(rawLine)
                ownedLine = stripped
                cleanedSub = stripped[...]
            } else {
                cleanedSub = rawLine
            }

            let mayPanic = Self.utf8ContainsSlow(cleanedSub.utf8, "panicked at ")
            let mayLevel = Self.utf8ContainsSlow(cleanedSub.utf8, "WARN")
                || Self.utf8ContainsSlow(cleanedSub.utf8, "ERROR")
                || Self.utf8ContainsSlow(cleanedSub.utf8, "FATAL")
                || Self.utf8ContainsSlow(cleanedSub.utf8, "CRITICAL")
            guard mayPanic || mayLevel else { continue }

            let line = ownedLine ?? String(cleanedSub)
            let range = NSRange(line.startIndex..., in: line)
            if mayPanic,
               let match = Self.panic?.firstMatch(in: line, range: range),
               let frameRange = Range(match.range(at: 1), in: line),
               let restRange = Range(match.range(at: 2), in: line) {
                let date = Self.dateSlowPath(in: line, range: range) ?? Date()
                var message = String(line[restRange]).trimmingCharacters(in: .whitespaces)
                if message.isEmpty, let continuation = Self.nextLineSlow(in: text, cursor: &cursor, atEnd: &atEnd) {
                    let stripped = continuation.utf8.contains(0x1B) ? Self.stripANSISlow(continuation) : String(continuation)
                    message = stripped.trimmingCharacters(in: .whitespaces)
                }
                events.append(ErrorEvent(source: source, level: .fault, message: "panic: \(message)",
                                         topFrame: String(line[frameRange]), context: ["file": file], date: date))
                continue
            }
            guard mayLevel,
                  let match = Self.level?.firstMatch(in: line, range: range),
                  let levelRange = Range(match.range(at: 1), in: line) else { continue }
            let date = Self.dateSlowPath(in: line, range: range) ?? Date()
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

    static func dateSlowPath(in line: String, range: NSRange) -> Date? {
        guard let match = timestamp?.firstMatch(in: line, range: range),
              let matchRange = Range(match.range(at: 1), in: line) else { return nil }
        let slice = line[matchRange]
        let value = String(slice)
        if slice.utf8.contains(UInt8(ascii: ".")), let parsed = try? fractionalISO8601.parse(value) {
            return parsed
        }
        return try? plainISO8601.parse(value)
    }

    private static func stripANSISlow(_ raw: Substring) -> String {
        let line = String(raw)
        return ansi?.stringByReplacingMatches(in: line, range: NSRange(line.startIndex..., in: line), withTemplate: "") ?? line
    }

    private static func nextLineSlow(in text: String, cursor: inout String.Index, atEnd: inout Bool) -> Substring? {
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

    private static func utf8ContainsSlow(_ haystack: Substring.UTF8View, _ needle: StaticString) -> Bool {
        let needleLength = needle.utf8CodeUnitCount
        guard haystack.count >= needleLength else { return false }
        return needle.withUTF8Buffer { needleBuffer in
            let first = needleBuffer[0]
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
