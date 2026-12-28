import Foundation

nonisolated extension DiffUnifiedPatchEngine {
    private enum FastHunkCounts {
        case parsed((old: Int, new: Int)?)
        case needsSlowPath
    }

    /// Parses the old and new line counts of a `@@ -a,b +c,d @@` hunk header.
    func hunkCounts(_ header: String) -> (old: Int, new: Int)? {
        var copy = header
        return copy.withUTF8 { bytes in
            switch parseHunkCountsFast(bytes, start: 0, end: bytes.count) {
            case .parsed(let value): return value
            case .needsSlowPath: return parseHunkCountsSlow(header)
            }
        }
    }

    /// Reconstructs the `old` and `new` full-file sides from a bounded remote unified patch.
    func remoteSides(_ patch: String, status: String, contextLimit: Int) -> (old: String?, new: String?)? {
        let wantOld = status != "added" && status != "untracked"
        let wantNew = status != "deleted"
        var copy = patch
        return copy.withUTF8 { bytes in
            let count = bytes.count
            guard count >= 3 else { return nil }
            var oldBytes: [UInt8] = []
            var newBytes: [UInt8] = []
            if wantOld { oldBytes.reserveCapacity(count) }
            if wantNew { newBytes.reserveCapacity(count) }

            var inHunk = false
            var expectedOld = 0, expectedNew = 0
            var seenOld = 0, seenNew = 0
            var leadingContext = 0, trailingContext = 0
            var changed = false

            var lineStart = 0
            while lineStart <= count {
                var lineEnd = lineStart
                while lineEnd < count {
                    if bytes[lineEnd] == 0x0A && (lineEnd == 0 || bytes[lineEnd - 1] != 0x0D) { break }
                    lineEnd &+= 1
                }

                if hasHunkPrefix(bytes, start: lineStart, end: lineEnd) {
                    if inHunk && (seenOld != expectedOld || seenNew != expectedNew) { return nil }
                    if inHunk && (leadingContext >= contextLimit || trailingContext >= contextLimit) { return nil }
                    guard let counts = parseHunkCountsLine(bytes, start: lineStart, end: lineEnd) else { return nil }
                    expectedOld = counts.old
                    expectedNew = counts.new
                    seenOld = 0
                    seenNew = 0
                    leadingContext = 0
                    trailingContext = 0
                    changed = false
                    inHunk = true
                } else if inHunk && lineStart < lineEnd {
                    guard let marker = leadingDiffMarker(bytes, start: lineStart, end: lineEnd) else { return nil }
                    if marker != 0x5C {
                        let bodyStart = lineStart &+ 1
                        switch marker {
                        case 0x20:
                            seenOld &+= 1
                            seenNew &+= 1
                            if wantOld {
                                oldBytes.append(contentsOf: bytes[bodyStart..<lineEnd])
                                oldBytes.append(0x0A)
                            }
                            if wantNew {
                                newBytes.append(contentsOf: bytes[bodyStart..<lineEnd])
                                newBytes.append(0x0A)
                            }
                            if changed { trailingContext &+= 1 } else { leadingContext &+= 1 }
                        case 0x2D:
                            seenOld &+= 1
                            if wantOld {
                                oldBytes.append(contentsOf: bytes[bodyStart..<lineEnd])
                                oldBytes.append(0x0A)
                            }
                            changed = true
                            trailingContext = 0
                        case 0x2B:
                            seenNew &+= 1
                            if wantNew {
                                newBytes.append(contentsOf: bytes[bodyStart..<lineEnd])
                                newBytes.append(0x0A)
                            }
                            changed = true
                            trailingContext = 0
                        default:
                            return nil
                        }
                    }
                }

                if lineEnd == count { break }
                lineStart = lineEnd &+ 1
            }

            guard inHunk, seenOld == expectedOld, seenNew == expectedNew,
                  leadingContext < contextLimit, trailingContext < contextLimit else { return nil }
            return (wantOld ? String(decoding: oldBytes, as: UTF8.self) : nil,
                    wantNew ? String(decoding: newBytes, as: UTF8.self) : nil)
        }
    }

    // MARK: - Hunk Header Parsers

    func parseHunkStarts(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> (old: Int, new: Int)? {
        var i = start
        while i < end && bytes[i] == 0x20 { i &+= 1 }
        while i < end && bytes[i] != 0x20 {
            if bytes[i] >= 0x80 { return parseHunkStartsSlow(bytes, start: start, end: end) }
            i &+= 1
        }
        while i < end && bytes[i] == 0x20 { i &+= 1 }
        let f1Start = i
        while i < end && bytes[i] != 0x20 {
            if bytes[i] >= 0x80 { return parseHunkStartsSlow(bytes, start: start, end: end) }
            i &+= 1
        }
        let f1End = i
        while i < end && bytes[i] == 0x20 { i &+= 1 }
        let f2Start = i
        while i < end && bytes[i] != 0x20 {
            if bytes[i] >= 0x80 { return parseHunkStartsSlow(bytes, start: start, end: end) }
            i &+= 1
        }
        let f2End = i
        if i < end && i &+ 1 < end && bytes[i &+ 1] >= 0x80 {
            return parseHunkStartsSlow(bytes, start: start, end: end)
        }
        guard f1End > f1Start, f2End > f2Start, bytes[f1Start] == 0x2D, bytes[f2Start] == 0x2B,
              let old = parseFirstCommaInt(bytes, start: f1Start &+ 1, end: f1End),
              let new = parseFirstCommaInt(bytes, start: f2Start &+ 1, end: f2End) else { return nil }
        return (old, new)
    }

    private func parseFirstCommaInt(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Int? {
        var i = start
        while i < end && bytes[i] == 0x2C { i &+= 1 }
        var tokenEnd = i
        while tokenEnd < end && bytes[tokenEnd] != 0x2C { tokenEnd &+= 1 }
        return parseSignedInt(bytes, start: i, end: tokenEnd)
    }

    private func parseHunkStartsSlow(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> (old: Int, new: Int)? {
        let line = String(decoding: bytes[start..<end], as: UTF8.self)
        let fields = line.split(separator: " ")
        guard fields.count >= 3, fields[1].hasPrefix("-"), fields[2].hasPrefix("+"),
              let old = Int(fields[1].dropFirst().split(separator: ",").first ?? ""),
              let new = Int(fields[2].dropFirst().split(separator: ",").first ?? "") else { return nil }
        return (old, new)
    }

    private func parseHunkCountsLine(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> (old: Int, new: Int)? {
        switch parseHunkCountsFast(bytes, start: start, end: end) {
        case .parsed(let value): return value
        case .needsSlowPath: return parseHunkCountsSlow(String(decoding: bytes[start..<end], as: UTF8.self))
        }
    }

    private func parseHunkCountsFast(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> FastHunkCounts {
        let len = end &- start
        guard len >= 6 else { return .parsed(nil) }
        for k in 0..<4 {
            let b = bytes[start &+ k]
            if b >= 0x80 || b == 0x0D { return .needsSlowPath }
        }
        var marker = -1
        var i = start &+ 3
        let limit = end &- 2
        while i < limit {
            let b = bytes[i]
            if b >= 0x80 { return .needsSlowPath }
            if b == 0x20 && bytes[i &+ 1] == 0x40 && bytes[i &+ 2] == 0x40 {
                if i &+ 3 < end && bytes[i &+ 3] >= 0x80 { return .needsSlowPath }
                marker = i
                break
            }
            i &+= 1
        }
        guard marker >= 0 else { return .parsed(nil) }

        var p = start &+ 3
        while p < marker && bytes[p] == 0x20 { p &+= 1 }
        let r0Start = p
        while p < marker && bytes[p] != 0x20 { p &+= 1 }
        let r0End = p
        while p < marker && bytes[p] == 0x20 { p &+= 1 }
        let r1Start = p
        while p < marker && bytes[p] != 0x20 { p &+= 1 }
        let r1End = p
        guard r0End > r0Start, r1End > r1Start,
              let old = parseHunkRangeCount(bytes, start: r0Start, end: r0End, prefix: 0x2D),
              let new = parseHunkRangeCount(bytes, start: r1Start, end: r1End, prefix: 0x2B) else { return .parsed(nil) }
        return .parsed((old, new))
    }

    private func parseHunkRangeCount(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int, prefix: UInt8) -> Int? {
        guard start < end, bytes[start] == prefix else { return nil }
        var comma = -1
        var i = start &+ 1
        while i < end {
            if bytes[i] == 0x2C { comma = i; break }
            i &+= 1
        }
        let firstEnd = comma >= 0 ? comma : end
        guard let lineStart = parseSignedInt(bytes, start: start &+ 1, end: firstEnd), lineStart >= 0 else { return nil }
        guard comma >= 0 else { return 1 }
        guard let count = parseSignedInt(bytes, start: comma &+ 1, end: end), count >= 0 else { return nil }
        return count
    }

    private func parseHunkCountsSlow(_ header: String) -> (old: Int, new: Int)? {
        guard let start = header.index(header.startIndex, offsetBy: 3, limitedBy: header.endIndex),
              let end = header[start...].range(of: " @@") else { return nil }
        let ranges = header[start..<end.lowerBound].split(separator: " ")
        guard ranges.count >= 2,
              let old = hunkCountSlow(ranges[0], prefix: "-"),
              let new = hunkCountSlow(ranges[1], prefix: "+") else { return nil }
        return (old, new)
    }

    private func hunkCountSlow(_ range: Substring, prefix: Character) -> Int? {
        guard range.first == prefix else { return nil }
        let value = range.dropFirst().split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
        guard let start = Int(value[0]), start >= 0 else { return nil }
        guard value.count == 2 else { return 1 }
        guard let count = Int(value[1]), count >= 0 else { return nil }
        return count
    }

    // MARK: - Line & Int Byte Primitives

    func endsWithStandaloneLF(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = bytes.count
        return count > 0 && bytes[count &- 1] == 0x0A && (count == 1 || bytes[count &- 2] != 0x0D)
    }

    func hasHunkPrefix(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        guard end &- start >= 3, bytes[start] == 0x40, bytes[start &+ 1] == 0x40, bytes[start &+ 2] == 0x20 else {
            return false
        }
        if start &+ 3 < end && bytes[start &+ 3] >= 0x80 {
            return String(decoding: bytes[start..<end], as: UTF8.self).hasPrefix("@@ ")
        }
        return true
    }

    func lineHasPrefixByte(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int, byte: UInt8) -> Bool {
        guard start < end, bytes[start] == byte else { return false }
        if start &+ 1 < end && bytes[start &+ 1] >= 0x80 {
            return String(decoding: bytes[start..<end], as: UTF8.self).first == Character(UnicodeScalar(byte))
        }
        return true
    }

    private func leadingDiffMarker(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> UInt8? {
        let b = bytes[start]
        guard b == 0x20 || b == 0x2D || b == 0x2B || b == 0x5C else { return nil }
        if start &+ 1 < end && bytes[start &+ 1] >= 0x80 {
            guard String(decoding: bytes[start..<end], as: UTF8.self).first == Character(UnicodeScalar(b)) else { return nil }
        }
        return b
    }

    private func parseSignedInt(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Int? {
        guard start < end else { return nil }
        var i = start
        var negative = false
        if bytes[i] == 0x2D { negative = true; i &+= 1 } else if bytes[i] == 0x2B { i &+= 1 }
        guard i < end else { return nil }
        var acc = 0
        while i < end {
            let b = bytes[i]
            guard b >= 0x30 && b <= 0x39 else { return nil }
            let (mul, o1) = acc.multipliedReportingOverflow(by: 10)
            if o1 { return nil }
            let digit = Int(b &- 0x30)
            let (next, o2) = negative ? mul.subtractingReportingOverflow(digit) : mul.addingReportingOverflow(digit)
            if o2 { return nil }
            acc = next
            i &+= 1
        }
        return acc
    }
}
