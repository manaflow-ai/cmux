import Foundation

nonisolated extension DocumentTitleRule {
    /// A Markdown document's own title: a front-matter `title:`, else its first heading when that is
    /// an H1 (ATX `# T` or setext `T` over `===`). Nil when the first heading is a lower level or
    /// there is none. Fenced code and HTML comments are skipped.
    private nonisolated static let frontMatterTitleTrimSet = CharacterSet(charactersIn: " \t\"'")

    @inline(__always)
    private static func trimWhitespacesFast(_ s: Substring) -> Substring {
        let utf8 = s.utf8
        var start = utf8.startIndex
        let endIdx = utf8.endIndex
        while start < endIdx, utf8[start] == 0x20 || utf8[start] == 0x09 {
            start = utf8.index(after: start)
        }
        if start == endIdx { return s[start..<start] }
        if utf8[start] >= 0x80 { return Substring(s.trimmingCharacters(in: .whitespaces)) }
        var end = endIdx
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x20 || b == 0x09 {
                end = prev
            } else if b >= 0x80 {
                return Substring(s.trimmingCharacters(in: .whitespaces))
            } else {
                break
            }
        }
        return s[start..<end]
    }

    @inline(__always)
    private static func trimFrontMatterTitle(_ s: Substring) -> String {
        let utf8 = s.utf8
        var start = utf8.startIndex
        let endIdx = utf8.endIndex
        while start < endIdx {
            let b = utf8[start]
            if b == 0x20 || b == 0x09 || b == 0x22 || b == 0x27 {
                start = utf8.index(after: start)
            } else {
                break
            }
        }
        var end = endIdx
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x20 || b == 0x09 || b == 0x22 || b == 0x27 {
                end = prev
            } else {
                break
            }
        }
        return String(s[start..<end])
    }

    /// Next `\n`-delimited line (matching `String.split(separator: "\n", omittingEmptySubsequences: false)`
    /// where `\r\n` is a single grapheme cluster not equal to `\n`), stripping a trailing lone `\r`.
    @inline(__always)
    private static func nextLine(in slice: Substring, cursor: inout String.Index, done: inout Bool) -> Substring? {
        if done { return nil }
        let utf8 = slice.utf8
        let endIdx = utf8.endIndex
        let lineStart = cursor
        var i = lineStart
        var prevCR = false
        while i < endIdx {
            let b = utf8[i]
            if b == 0x0A && !prevCR {
                var lineEnd = i
                if lineEnd > lineStart {
                    let prev = utf8.index(before: lineEnd)
                    if utf8[prev] == 0x0D { lineEnd = prev }
                }
                cursor = utf8.index(after: i)
                return slice[lineStart..<lineEnd]
            }
            prevCR = (b == 0x0D)
            i = utf8.index(after: i)
        }
        done = true
        var lineEnd = endIdx
        if lineEnd > lineStart {
            let prev = utf8.index(before: lineEnd)
            if utf8[prev] == 0x0D { lineEnd = prev }
        }
        return slice[lineStart..<lineEnd]
    }

    private static func stripClosingHashes(_ title: String) -> String {
        var copy = title
        let fast: String? = copy.withUTF8 { buf in
            let count = buf.count
            if count == 0 { return title }
            var end = count
            while end > 0 {
                let b = buf[end - 1]
                if b == 0x20 || (b >= 0x09 && b <= 0x0D) { end -= 1 }
                else if b >= 0x80 { return nil }
                else { break }
            }
            let hashEnd = end
            while end > 0, buf[end - 1] == 0x23 { end -= 1 } // '#'
            guard end < hashEnd else { return title }
            if end == 0 { return "" }
            let before = buf[end - 1]
            if before >= 0x80 { return nil }
            if before == 0x20 || (before >= 0x09 && before <= 0x0D) {
                return String(decoding: UnsafeBufferPointer(rebasing: buf[0..<(end - 1)]), as: UTF8.self)
            }
            return title
        }
        if let fast { return fast }
        var out = title
        if let match = Self.closingHashesRegex?.firstMatch(in: out, range: NSRange(out.startIndex..., in: out)),
           let closing = Range(match.range, in: out) { out.removeSubrange(closing) }
        return out
    }

    public static func heading(in text: String) -> String? {
        let head: Substring = text.utf8.count <= headLimit ? text[...] : text.prefix(headLimit)
        var cursor = head.startIndex
        var done = false
        guard var firstRaw = nextLine(in: head, cursor: &cursor, done: &done) else { return nil }
        if firstRaw.hasPrefix("\u{FEFF}") { firstRaw = firstRaw.dropFirst() }

        // Front matter: a `---` first line closed by `---` or `...` within 40 lines (else a rule, not YAML).
        var buffered: [Substring] = []
        var bufferedIndex = 0
        if trimWhitespacesFast(firstRaw) == "---" {
            let savedCursor = cursor
            let savedDone = done
            var titleLine: Substring?
            var closed = false
            for _ in 0..<40 {
                guard let candidate = nextLine(in: head, cursor: &cursor, done: &done) else { break }
                let trimmed = trimWhitespacesFast(candidate)
                if trimmed == "---" || trimmed == "..." {
                    closed = true
                    break
                }
                if titleLine == nil, candidate.utf8.starts(with: "title:".utf8) {
                    titleLine = candidate
                }
            }
            if closed {
                if let titleLine {
                    let value = clean(trimFrontMatterTitle(titleLine.dropFirst(6)))
                    if !value.isEmpty { return value }
                }
            } else {
                // Not front matter: rewind and process line 0 as a normal line.
                cursor = savedCursor
                done = savedDone
                buffered = [firstRaw]
            }
        } else {
            buffered = [firstRaw]
        }

        var fenceChar: UInt8 = 0
        var fenceLen = 0
        var comment = false
        var paragraph: [Substring] = []
        while bufferedIndex < buffered.count || !done {
            let raw: Substring
            if bufferedIndex < buffered.count {
                raw = buffered[bufferedIndex]
                bufferedIndex += 1
            } else if let next = nextLine(in: head, cursor: &cursor, done: &done) {
                raw = next
            } else {
                break
            }
            var indent = 0
            for b in raw.utf8 {
                if b == 0x20 { indent += 1 }
                else if b == 0x09 { indent = (indent / 4 + 1) * 4 }
                else { break }
            }
            let line = trimWhitespacesFast(raw)
            if fenceLen > 0 { // closed by a run of its character at least as long, and nothing else
                if indent < 4 {
                    let u = line.utf8
                    var idx = u.startIndex
                    var run = 0
                    while idx < u.endIndex, u[idx] == fenceChar {
                        run += 1
                        idx = u.index(after: idx)
                    }
                    if run >= fenceLen, line[idx...].allSatisfy(\.isWhitespace) {
                        fenceLen = 0
                        fenceChar = 0
                    }
                }
                continue
            }
            if comment {
                if line.utf8.count >= 3, line.contains("-->") { comment = false }
                continue
            }
            if indent > 3 { // indented code, or a paragraph's continuation
                if !paragraph.isEmpty { paragraph.append(line) }
                continue
            }
            let u = line.utf8
            if u.isEmpty {
                paragraph.removeAll(keepingCapacity: true)
                continue
            }
            let firstByte = u[u.startIndex]
            if (firstByte == 0x60 || firstByte == 0x7E) && u.count >= 3 { // '`' or '~'
                var run = 0
                for b in u {
                    if b == firstByte { run += 1 } else { break }
                }
                if run >= 3 {
                    fenceChar = firstByte
                    fenceLen = run
                    paragraph.removeAll(keepingCapacity: true)
                    continue
                }
            }
            if firstByte == 0x3C, line.hasPrefix("<!--") {
                comment = !line.contains("-->")
                paragraph.removeAll(keepingCapacity: true)
                continue
            }
            if firstByte == 0x23 { // '#'
                var idx = u.startIndex
                var level = 0
                while idx < u.endIndex, u[idx] == 0x23 {
                    level += 1
                    idx = u.index(after: idx)
                }
                let rest = line[idx...]
                if level <= 6, rest.isEmpty || rest.utf8.first == 0x20 || rest.utf8.first == 0x09 {
                    guard level == 1 else { return nil }
                    let trimmedRest = trimWhitespacesFast(rest)
                    let title = stripClosingHashes(String(trimmedRest))
                    let cleaned = clean(title)
                    return cleaned.isEmpty ? nil : cleaned
                }
            }
            if !paragraph.isEmpty {
                if firstByte == 0x3D, u.allSatisfy({ $0 == 0x3D }) { // a setext H1: the paragraph above it
                    let cleaned = clean(paragraph.joined(separator: " "))
                    return cleaned.isEmpty ? nil : cleaned
                }
                if firstByte == 0x2D, u.allSatisfy({ $0 == 0x2D }) { return nil } // a setext H2 comes first
            }
            paragraph.append(line)
        }
        return nil
    }

    private static let closingHashesRegex = try? NSRegularExpression(pattern: #"(^|\s)#+\s*$"#)
    private static let cleanReplacements: [(NSRegularExpression, String, UInt8)] = [
        (#"!?\[([^\]]*)\]\([^)]*\)"#, "$1", 1 << 0),
        (#"</?[A-Za-z][^>]*>"#, "", 1 << 1),
        (#"(\*\*|__)(\S(?:.*?\S)?)\1"#, "$2", 1 << 2),
        (#"(?<![\w*])\*(\S(?:.*?\S)?)\*(?![\w*])"#, "$1", 1 << 3),
        (#"`([^`]*)`"#, "$1", 1 << 4),
        (#"\\([!-/:-@\[-`{-~])"#, "$1", 1 << 5),
    ].compactMap { pattern, template, bit in
        (try? NSRegularExpression(pattern: pattern)).map { ($0, template, bit) }
    }

    /// A heading's text as a tab shows it: link and image text without their targets, no HTML tags,
    /// paired emphasis or code marks or escapes, one space between words.
    public static func clean(_ text: String) -> String {
        var copy = text
        var triggerMask: UInt8 = 0
        var isASCII = true
        copy.withUTF8 { buf in
            for b in buf {
                if b >= 0x80 { isASCII = false; continue }
                switch b {
                case 0x5B: triggerMask |= 1 << 0              // '['
                case 0x3C: triggerMask |= 1 << 1              // '<'
                case 0x2A: triggerMask |= (1 << 2) | (1 << 3) // '*'
                case 0x5F: triggerMask |= 1 << 2              // '_'
                case 0x60: triggerMask |= 1 << 4              // '`'
                case 0x5C: triggerMask |= 1 << 5              // '\'
                default: break
                }
            }
        }
        var current = text
        if triggerMask != 0 {
            for (regex, template, bit) in Self.cleanReplacements where (triggerMask & bit) != 0 {
                current = regex.stringByReplacingMatches(in: current, range: NSRange(current.startIndex..., in: current), withTemplate: template)
            }
        }
        if isASCII {
            var asciiCopy = current
            let collapsed: String = asciiCopy.withUTF8 { buf in
                let count = buf.count
                var i = 0
                while i < count, buf[i] == 0x20 || (buf[i] >= 0x09 && buf[i] <= 0x0D) { i += 1 }
                if i == count { return "" }
                var needsRewrite = (i > 0)
                var outLen = 0
                var inSpace = false
                var j = i
                var lastNonSpaceEnd = i
                while j < count {
                    let b = buf[j]
                    if b == 0x20 || (b >= 0x09 && b <= 0x0D) {
                        if b != 0x20 || inSpace { needsRewrite = true }
                        inSpace = true
                    } else {
                        if inSpace { outLen += 1; inSpace = false }
                        outLen += 1
                        lastNonSpaceEnd = j + 1
                    }
                    j += 1
                }
                if lastNonSpaceEnd < count { needsRewrite = true }
                if !needsRewrite {
                    if outLen <= titleLimit { return current }
                    return String(decoding: UnsafeBufferPointer(rebasing: buf[0..<titleLimit]), as: UTF8.self) + "…"
                }
                let cap = min(outLen, titleLimit)
                let built = String(unsafeUninitializedCapacity: cap) { dst in
                    var w = 0
                    var pendingSpace = false
                    var k = i
                    while k < lastNonSpaceEnd && w < cap {
                        let b = buf[k]
                        if b == 0x20 || (b >= 0x09 && b <= 0x0D) {
                            pendingSpace = true
                        } else {
                            if pendingSpace {
                                dst[w] = 0x20
                                w += 1
                                pendingSpace = false
                                if w == cap { break }
                            }
                            dst[w] = b
                            w += 1
                        }
                        k += 1
                    }
                    return w
                }
                return outLen > titleLimit ? built + "…" : built
            }
            return collapsed
        }
        current = current.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return current.count > titleLimit ? String(current.prefix(titleLimit)) + "…" : current
    }
}
