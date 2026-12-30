import Foundation

extension LogLineParser {
    private struct LineScan {
        var hasEsc = false
        var hasPanic = false
        var hasNonASCIIOrCR = false
        var needsFallback = false
        var levelKind: ErrorLevel?
        var levelEnd = 0
    }

    private struct PanicMatch {
        let frameStart: Int
        let frameEnd: Int
        let restStart: Int
        let restEnd: Int
    }

    func parseEvents(bytes: UnsafeBufferPointer<UInt8>) -> [ErrorEvent] {
        let total = bytes.count
        guard let base = bytes.baseAddress else { return [] }
        let context = ["file": file]
        var events: [ErrorEvent] = []
        var strippedScratch: [UInt8] = []
        var cursor = 0
        var atEnd = false

        while let rawRange = Self.nextLineRange(base: base, count: total, cursor: &cursor, atEnd: &atEnd) {
            if rawRange.count < 4 { continue }
            let scan = Self.scanLine(base: base, start: rawRange.lowerBound, end: rawRange.upperBound)
            if !scan.hasEsc && !scan.hasPanic && scan.levelKind == nil && !scan.needsFallback { continue }

            if scan.hasEsc {
                Self.stripANSI(base: base, start: rawRange.lowerBound, end: rawRange.upperBound, into: &strippedScratch)
                if strippedScratch.count < 4 { continue }
                let reScan = strippedScratch.withUnsafeBufferPointer { buf -> LineScan in
                    guard let b = buf.baseAddress else { return LineScan() }
                    return Self.scanLine(base: b, start: 0, end: buf.count)
                }
                if !reScan.hasPanic && reScan.levelKind == nil && !reScan.needsFallback { continue }
                if let event = strippedScratch.withUnsafeBufferPointer({ buf in
                    self.parseMatchedLine(
                        buf: buf, start: 0, end: buf.count, scan: reScan,
                        fullBase: base, fullCount: total, cursor: &cursor, atEnd: &atEnd, context: context
                    )
                }) {
                    events.append(event)
                }
                continue
            }

            if let event = parseMatchedLine(
                buf: bytes, start: rawRange.lowerBound, end: rawRange.upperBound, scan: scan,
                fullBase: base, fullCount: total, cursor: &cursor, atEnd: &atEnd, context: context
            ) {
                events.append(event)
            }
        }
        return events
    }

    private func parseMatchedLine(
        buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        scan: LineScan,
        fullBase: UnsafePointer<UInt8>,
        fullCount: Int,
        cursor: inout Int,
        atEnd: inout Bool,
        context: [String: String]
    ) -> ErrorEvent? {
        guard let base = buf.baseAddress else { return nil }

        if scan.hasPanic {
            if let panicMatch = Self.matchPanicASCII(base: base, start: start, end: end) {
                let date = Self.parseLeadingTimestamp(base: base, start: start, end: end) ?? Date()
                var message = Self.trimSpacesString(base: base, start: panicMatch.restStart, end: panicMatch.restEnd)
                if message.isEmpty,
                   let contRange = Self.nextLineRange(base: fullBase, count: fullCount, cursor: &cursor, atEnd: &atEnd) {
                    message = Self.extractContinuationMessage(base: fullBase, range: contRange)
                }
                let frame = Self.decodeUTF8(base: base, start: panicMatch.frameStart, end: panicMatch.frameEnd)
                return ErrorEvent(source: source, level: .fault, message: "panic: \(message)",
                                  topFrame: frame, context: context, date: date)
            } else if scan.hasNonASCIIOrCR {
                let line = Self.decodeUTF8(base: base, start: start, end: end)
                let nsRange = NSRange(line.startIndex..., in: line)
                if let match = Self.panic?.firstMatch(in: line, range: nsRange),
                   let frameRange = Range(match.range(at: 1), in: line),
                   let restRange = Range(match.range(at: 2), in: line) {
                    let date = Self.dateSlowPath(in: line, range: nsRange) ?? Date()
                    var message = String(line[restRange]).trimmingCharacters(in: .whitespaces)
                    if message.isEmpty,
                       let contRange = Self.nextLineRange(base: fullBase, count: fullCount, cursor: &cursor, atEnd: &atEnd) {
                        message = Self.extractContinuationMessage(base: fullBase, range: contRange)
                    }
                    return ErrorEvent(source: source, level: .fault, message: "panic: \(message)",
                                      topFrame: String(line[frameRange]), context: context, date: date)
                }
            }
        }

        if let levelKind = scan.levelKind, !scan.needsFallback {
            let date = Self.parseLeadingTimestamp(base: base, start: start, end: end) ?? Date()
            let trimmed = Self.trimMessageSlice(base: base, start: scan.levelEnd, end: end)
            let message = trimmed.isEmpty ? Self.decodeUTF8(base: base, start: start, end: end) : trimmed
            return ErrorEvent(source: source, level: levelKind, message: message, context: context, date: date)
        }

        if scan.needsFallback {
            let line = Self.decodeUTF8(base: base, start: start, end: end)
            let nsRange = NSRange(line.startIndex..., in: line)
            guard let match = Self.level?.firstMatch(in: line, range: nsRange),
                  let levelRange = Range(match.range(at: 1), in: line) else { return nil }
            let date = Self.dateSlowPath(in: line, range: nsRange) ?? Date()
            let level: ErrorLevel = switch line[levelRange] {
            case "WARN", "WARNING": .warning
            case "ERROR": .error
            default: .fault
            }
            let message = line[levelRange.upperBound...].trimmingCharacters(in: Self.messageTrimSet)
            return ErrorEvent(source: source, level: level, message: message.isEmpty ? line : message,
                              context: context, date: date)
        }
        return nil
    }

    private static func scanLine(base: UnsafePointer<UInt8>, start: Int, end: Int) -> LineScan {
        var result = LineScan()
        var i = start
        while i < end {
            let b = base[i]
            if b == 0x1B { result.hasEsc = true; return result }
            if b >= 0x80 || b == 0x0D { result.hasNonASCIIOrCR = true }
            if b == 0x70, !result.hasPanic, i + 12 <= end, matchesExact(base, i, "panicked at ") {
                result.hasPanic = true
            } else if result.levelKind == nil && !result.needsFallback {
                switch b {
                case 0x57:
                    if i + 4 <= end, base[i + 1] == 0x41, base[i + 2] == 0x52, base[i + 3] == 0x4E {
                        let isWarnLong = i + 7 <= end && base[i + 4] == 0x49 && base[i + 5] == 0x4E && base[i + 6] == 0x47
                        checkLevelBoundary(base: base, start: start, end: end, wordStart: i,
                                           wordEnd: isWarnLong ? i + 7 : i + 4, kind: .warning, into: &result)
                    }
                case 0x45:
                    if i + 5 <= end, base[i + 1] == 0x52, base[i + 2] == 0x52, base[i + 3] == 0x4F, base[i + 4] == 0x52 {
                        checkLevelBoundary(base: base, start: start, end: end, wordStart: i, wordEnd: i + 5, kind: .error, into: &result)
                    }
                case 0x46:
                    if i + 5 <= end, base[i + 1] == 0x41, base[i + 2] == 0x54, base[i + 3] == 0x41, base[i + 4] == 0x4C {
                        checkLevelBoundary(base: base, start: start, end: end, wordStart: i, wordEnd: i + 5, kind: .fault, into: &result)
                    }
                case 0x43:
                    if i + 8 <= end, matchesExact(base, i, "CRITICAL") {
                        checkLevelBoundary(base: base, start: start, end: end, wordStart: i, wordEnd: i + 8, kind: .fault, into: &result)
                    }
                default: break
                }
            }
            i += 1
        }
        return result
    }

    @inline(__always)
    private static func checkLevelBoundary(
        base: UnsafePointer<UInt8>, start: Int, end: Int, wordStart: Int, wordEnd: Int,
        kind: ErrorLevel, into result: inout LineScan
    ) {
        if wordStart > start {
            let prev = base[wordStart - 1]
            if prev >= 0x80 { result.needsFallback = true; return }
            if isASCIIWord(prev) { return }
        }
        if wordEnd < end {
            let next = base[wordEnd]
            if next >= 0x80 { result.needsFallback = true; return }
            if isASCIIWord(next) { return }
        }
        result.levelKind = kind
        result.levelEnd = wordEnd
    }

    private static func matchPanicASCII(base: UnsafePointer<UInt8>, start: Int, end: Int) -> PanicMatch? {
        var i = start
        while i + 12 <= end {
            if base[i] == 0x70, matchesExact(base, i, "panicked at ") {
                let frameStart = i + 12
                var p = frameStart
                while p < end, !isASCIISpace(base[p]), base[p] != 0x3A {
                    if base[p] >= 0x80 || base[p] == 0x0D { return nil }
                    p += 1
                }
                if p > frameStart, p < end, base[p] == 0x3A {
                    p += 1
                    let lineNumStart = p
                    while p < end, isASCIIDigit(base[p]) { p += 1 }
                    if p > lineNumStart {
                        let frameEnd = p
                        if p + 1 < end, base[p] == 0x3A, isASCIIDigit(base[p + 1]) {
                            p += 2
                            while p < end, isASCIIDigit(base[p]) { p += 1 }
                        }
                        if p < end, base[p] == 0x3A { p += 1 }
                        while p < end, isASCIISpace(base[p]) {
                            if base[p] == 0x0D { return nil }
                            p += 1
                        }
                        for q in p..<end where base[q] == 0x0D { return nil }
                        return PanicMatch(frameStart: frameStart, frameEnd: frameEnd, restStart: p, restEnd: end)
                    }
                }
            }
            i += 1
        }
        return nil
    }

    static func parseLeadingTimestamp(base: UnsafePointer<UInt8>, start: Int, end: Int) -> Date? {
        var i = start
        while i < end, isASCIISpace(base[i]) { i += 1 }
        if i < end, base[i] >= 0x80 {
            let line = decodeUTF8(base: base, start: start, end: end)
            return dateSlowPath(in: line, range: NSRange(line.startIndex..., in: line))
        }
        guard i + 20 <= end,
              isASCIIDigit(base[i]), isASCIIDigit(base[i + 1]), isASCIIDigit(base[i + 2]), isASCIIDigit(base[i + 3]),
              base[i + 4] == 0x2D, isASCIIDigit(base[i + 5]), isASCIIDigit(base[i + 6]),
              base[i + 7] == 0x2D, isASCIIDigit(base[i + 8]), isASCIIDigit(base[i + 9]),
              base[i + 10] == 0x54,
              isASCIIDigit(base[i + 11]), isASCIIDigit(base[i + 12]),
              base[i + 13] == 0x3A, isASCIIDigit(base[i + 14]), isASCIIDigit(base[i + 15]),
              base[i + 16] == 0x3A, isASCIIDigit(base[i + 17]), isASCIIDigit(base[i + 18]) else { return nil }
        var p = i + 19
        var fraction: Double = 0
        var fracDigits = 0
        if p < end, base[p] == 0x2E {
            p += 1
            let fStart = p
            var scale = 0.1
            while p < end, isASCIIDigit(base[p]) {
                if fracDigits < 9 { fraction += Double(base[p] - 0x30) * scale; scale *= 0.1 }
                fracDigits += 1
                p += 1
            }
            guard p > fStart else { return nil }
        }
        guard p < end, base[p] == 0x5A else { return nil }
        let year = Int(base[i] - 0x30) * 1000 + Int(base[i + 1] - 0x30) * 100
            + Int(base[i + 2] - 0x30) * 10 + Int(base[i + 3] - 0x30)
        let month = Int(base[i + 5] - 0x30) * 10 + Int(base[i + 6] - 0x30)
        let day = Int(base[i + 8] - 0x30) * 10 + Int(base[i + 9] - 0x30)
        let hour = Int(base[i + 11] - 0x30) * 10 + Int(base[i + 12] - 0x30)
        let minute = Int(base[i + 14] - 0x30) * 10 + Int(base[i + 15] - 0x30)
        let second = Int(base[i + 17] - 0x30) * 10 + Int(base[i + 18] - 0x30)
        guard month >= 1, month <= 12, day >= 1, day <= daysInMonth(year: year, month: month),
              hour <= 23, minute <= 59, second <= 59, fracDigits <= 9 else {
            let value = decodeUTF8(base: base, start: i, end: p + 1)
            if fracDigits > 0, let parsed = try? fractionalISO8601.parse(value) { return parsed }
            return try? plainISO8601.parse(value)
        }
        let y = year - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        return Date(timeIntervalSince1970: Double(days) * 86_400.0 + Double(hour * 3600 + minute * 60 + second) + fraction)
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return (year % 4 == 0) && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
        default: return 0
        }
    }

    private static func stripANSI(base: UnsafePointer<UInt8>, start: Int, end: Int, into out: inout [UInt8]) {
        out.removeAll(keepingCapacity: true)
        out.reserveCapacity(end - start)
        var i = start
        while i < end {
            if base[i] == 0x1B, i + 1 < end, base[i + 1] == 0x5B {
                var p = i + 2
                while p < end, (isASCIIDigit(base[p]) || base[p] == 0x3B) { p += 1 }
                if p < end, isASCIIAlpha(base[p]) { i = p + 1; continue }
            }
            out.append(base[i]); i += 1
        }
    }

    private static func extractContinuationMessage(base: UnsafePointer<UInt8>, range: Range<Int>) -> String {
        var hasEsc = false
        for i in range where base[i] == 0x1B { hasEsc = true; break }
        if hasEsc {
            var scratch: [UInt8] = []
            stripANSI(base: base, start: range.lowerBound, end: range.upperBound, into: &scratch)
            return scratch.withUnsafeBufferPointer { buf in
                guard let b = buf.baseAddress else { return "" }
                return trimSpacesString(base: b, start: 0, end: buf.count)
            }
        }
        return trimSpacesString(base: base, start: range.lowerBound, end: range.upperBound)
    }

    private static func nextLineRange(base: UnsafePointer<UInt8>, count: Int, cursor: inout Int, atEnd: inout Bool) -> Range<Int>? {
        guard !atEnd else { return nil }
        let start = cursor
        var i = start
        while i < count {
            if base[i] == 0x0A, (i == 0 || base[i - 1] != 0x0D) { cursor = i + 1; return start..<i }
            i += 1
        }
        atEnd = true; cursor = count
        return start..<count
    }

    private static func trimMessageSlice(base: UnsafePointer<UInt8>, start: Int, end: Int) -> String {
        var lo = start; var hi = end
        while lo < hi, isMessageTrimByte(base[lo]) { lo += 1 }
        while hi > lo, isMessageTrimByte(base[hi - 1]) { hi -= 1 }
        return lo < hi ? decodeUTF8(base: base, start: lo, end: hi) : ""
    }

    private static func trimSpacesString(base: UnsafePointer<UInt8>, start: Int, end: Int) -> String {
        var lo = start; var hi = end
        while lo < hi, (base[lo] == 0x20 || base[lo] == 0x09) { lo += 1 }
        while hi > lo, (base[hi - 1] == 0x20 || base[hi - 1] == 0x09) { hi -= 1 }
        if lo < hi, (base[lo] >= 0x80 || base[hi - 1] >= 0x80) {
            return decodeUTF8(base: base, start: lo, end: hi).trimmingCharacters(in: .whitespaces)
        }
        return lo < hi ? decodeUTF8(base: base, start: lo, end: hi) : ""
    }

    @inline(__always) private static func decodeUTF8(base: UnsafePointer<UInt8>, start: Int, end: Int) -> String {
        guard end > start else { return "" }
        return String(decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: end - start), as: UTF8.self)
    }
    @inline(__always) private static func isMessageTrimByte(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x3A || b == 0x5D || b == 0x2D || b == 0x09
    }
    @inline(__always) private static func isASCIIDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
    @inline(__always) private static func isASCIIAlpha(_ b: UInt8) -> Bool { (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) }
    @inline(__always) private static func isASCIIWord(_ b: UInt8) -> Bool { isASCIIAlpha(b) || isASCIIDigit(b) || b == 0x5F }
    @inline(__always) private static func isASCIISpace(_ b: UInt8) -> Bool { b == 0x20 || (b >= 0x09 && b <= 0x0D) }
    @inline(__always) private static func matchesExact(_ base: UnsafePointer<UInt8>, _ i: Int, _ lit: StaticString) -> Bool {
        lit.withUTF8Buffer { buf in
            for j in 0..<buf.count { if base[i + j] != buf[j] { return false } }
            return true
        }
    }
}
