import Foundation

/// Constructable single-pass UTF-8 scanner for `MiniTOML`.
struct MiniTOMLScanner: Sendable {
    private let utf8 = CodeRouterUTF8Scanner()
    fileprivate let lines = ConfigLineScanner()

    init() {}

    /// Parses `MiniTOML` tables and scalar values in a single UTF-8 pass without
    /// per-line `[Character]` array allocations or Foundation `trimmingCharacters` calls on ASCII.
    func parse(_ text: String) -> (values: [[String]: MiniTOML.Value], tables: Set<[String]>) {
        var values: [[String]: MiniTOML.Value] = [:]
        var tables: Set<[String]> = [[]]
        guard !text.isEmpty else { return (values, tables) }
        if text.utf8.count >= 64 { values.reserveCapacity(16) }
        utf8.withUTF8Bytes(text) { buf in
            var table: [String] = []
            var tableInserted = true
            var pos = 0
            let count = buf.count
            while pos < count {
                let lineStart = pos
                let (lineEnd, nextPos) = lines.scanLineEnd(buf, from: pos, count: count)
                pos = nextPos
                guard lineStart < lineEnd else { continue }
                let (s, e) = lines.trimHorizontalWhitespace(buf, start: lineStart, end: lineEnd)
                guard s < e else { continue }
                let first = buf[s]
                if first == 0x23 { continue }
                if first == 0x5B {
                    if s + 1 < e, buf[s + 1] == 0x5B { table = ["\u{0}array"]; tableInserted = false; continue }
                    if let close = closingBracket(buf, start: s, end: e) {
                        table = parseKeyPath(buf, start: s + 1, end: close)
                        for depth in 1...max(table.count, 1) {
                            tables.insert(depth == table.count ? table : Array(table.prefix(depth)))
                        }
                        tableInserted = true
                        continue
                    }
                }
                var cursor = LineCursor(buf: buf, pos: s, end: e)
                guard let key = cursor.readKey(scanner: self) else { continue }
                if !tableInserted {
                    tables.insert(table)
                    tableInserted = true
                }
                let path: [String]
                if table.isEmpty {
                    path = key
                } else {
                    var combined: [String] = []
                    combined.reserveCapacity(table.count + key.count)
                    combined.append(contentsOf: table)
                    combined.append(contentsOf: key)
                    path = combined
                }
                assign(path, below: table.count + 1, &cursor, values: &values, tables: &tables)
            }
        }
        return (values, tables)
    }

    /// `a.b."c.d"` -> `["a", "b", "c.d"]`.
    func parseKeyPath(_ text: String) -> [String] {
        utf8.withUTF8Bytes(text) { parseKeyPath($0, start: 0, end: $0.count) }
    }

    private func assign(_ path: [String], below base: Int, _ cursor: inout LineCursor,
                        values: inout [[String]: MiniTOML.Value], tables: inout Set<[String]>) {
        if base < path.count {
            for depth in base..<path.count { tables.insert(Array(path.prefix(depth))) }
        }
        cursor.skipSpaces()
        guard cursor.peek == 0x7B else {
            values[path] = cursor.readScalar(scanner: self)
            return
        }
        cursor.advance()
        tables.insert(path)
        values[path] = .other
        cursor.skipSpaces()
        while let b = cursor.peek {
            if b == 0x7D { cursor.advance(); return }
            if b == 0x2C { cursor.advance() } else {
                guard let key = cursor.readKey(scanner: self) else { return }
                var child: [String] = []
                child.reserveCapacity(path.count + key.count)
                child.append(contentsOf: path)
                child.append(contentsOf: key)
                assign(child, below: path.count + 1, &cursor, values: &values, tables: &tables)
            }
            cursor.skipSpaces()
        }
    }

    fileprivate func parseKeyPath(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> [String] {
        var hasDotOrQuote = false
        for i in start..<end {
            let b = buf[i]
            if b == 0x2E || b == 0x22 || b == 0x27 { hasDotOrQuote = true; break }
        }
        if !hasDotOrQuote {
            let (s, e) = lines.trimHorizontalWhitespace(buf, start: start, end: end)
            return s < e ? [lines.decodeSlice(buf, start: s, end: e)] : []
        }
        var parts: [String] = []
        var segStart = start, segHasQuote = false, quote: UInt8 = 0
        var scratch: [UInt8] = []
        for i in start..<end {
            let b = buf[i]
            if quote != 0 {
                if b == quote { quote = 0 } else { scratch.append(b) }
            } else if b == 0x22 || b == 0x27 {
                if !segHasQuote {
                    segHasQuote = true
                    scratch.removeAll(keepingCapacity: true)
                    if segStart < i { scratch.append(contentsOf: buf[segStart..<i]) }
                }
                quote = b
            } else if b == 0x2E {
                guard let seg = finishKeySegment(buf, segStart: segStart, segEnd: i, hasQuote: segHasQuote, scratch: scratch) else {
                    return []
                }
                parts.append(seg)
                segStart = i + 1; segHasQuote = false
            } else if segHasQuote {
                scratch.append(b)
            }
        }
        guard let last = finishKeySegment(buf, segStart: segStart, segEnd: end, hasQuote: segHasQuote, scratch: scratch) else {
            return []
        }
        parts.append(last)
        return parts
    }

    private func finishKeySegment(_ buf: UnsafeBufferPointer<UInt8>, segStart: Int, segEnd: Int,
                                  hasQuote: Bool, scratch: [UInt8]) -> String? {
        if !hasQuote {
            let (s, e) = lines.trimHorizontalWhitespace(buf, start: segStart, end: segEnd)
            return s < e ? lines.decodeSlice(buf, start: s, end: e) : nil
        }
        let decoded: String = scratch.withUnsafeBufferPointer { sbuf in
            let (s, e) = lines.trimHorizontalWhitespace(sbuf, start: 0, end: sbuf.count)
            return s < e ? lines.decodeSlice(sbuf, start: s, end: e) : ""
        }
        return decoded.isEmpty ? nil : decoded
    }

    private func closingBracket(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Int? {
        var quote: UInt8 = 0
        for i in start..<end {
            let b = buf[i]
            if quote != 0 {
                if b == quote { quote = 0 }
            } else if b == 0x22 || b == 0x27 {
                quote = b
            } else if b == 0x5D {
                return i
            }
        }
        return nil
    }

    fileprivate static let trueBytes: [UInt8] = Array("true".utf8)
    fileprivate static let falseBytes: [UInt8] = Array("false".utf8)

    private struct LineCursor {
        let buf: UnsafeBufferPointer<UInt8>
        var pos: Int
        let end: Int

        @inline(__always) var peek: UInt8? { pos < end ? buf[pos] : nil }
        @inline(__always) mutating func advance() { pos += 1 }
        @inline(__always) mutating func skipSpaces() {
            while pos < end, buf[pos] == 0x20 || buf[pos] == 0x09 { pos += 1 }
        }

        mutating func readKey(scanner: MiniTOMLScanner) -> [String]? {
            let keyStart = pos
            var quote: UInt8 = 0
            while pos < end {
                let b = buf[pos]; pos += 1
                if quote != 0 {
                    if b == quote { quote = 0 }
                } else if b == 0x22 || b == 0x27 {
                    quote = b
                } else if b == 0x3D {
                    let path = scanner.parseKeyPath(buf, start: keyStart, end: pos - 1)
                    return path.isEmpty ? nil : path
                } else if b == 0x2C || b == 0x7B || b == 0x7D || b == 0x23 {
                    return nil
                }
            }
            return nil
        }

        mutating func readScalar(scanner: MiniTOMLScanner) -> MiniTOML.Value {
            guard let open = peek else { return .other }
            if open == 0x22 || open == 0x27 {
                if pos + 2 < end, buf[pos + 1] == open, buf[pos + 2] == open { pos = end; return .other }
                pos += 1
                let contentStart = pos
                if open == 0x22 {
                    while pos < end {
                        let b = buf[pos]
                        if b == 0x5C { return readEscapedDoubleQuoted(contentStart: contentStart, scanner: scanner) }
                        if b == 0x22 {
                            let s = scanner.lines.decodeSlice(buf, start: contentStart, end: pos)
                            pos += 1
                            return .string(s)
                        }
                        pos += 1
                    }
                    return .other
                }
                while pos < end {
                    if buf[pos] == 0x27 {
                        let s = scanner.lines.decodeSlice(buf, start: contentStart, end: pos)
                        pos += 1
                        return .string(s)
                    }
                    pos += 1
                }
                return .other
            }
            if open == 0x5B { skipArray(); return .other }
            let bareStart = pos
            while pos < end {
                let b = buf[pos]
                if b == 0x2C || b == 0x7D || b == 0x23 { break }
                pos += 1
            }
            let (bs, be) = scanner.lines.trimHorizontalWhitespace(buf, start: bareStart, end: pos)
            if scanner.lines.equalsBytes(buf, start: bs, end: be, MiniTOMLScanner.trueBytes) { return .bool(true) }
            if scanner.lines.equalsBytes(buf, start: bs, end: be, MiniTOMLScanner.falseBytes) { return .bool(false) }
            return .other
        }

        private mutating func readEscapedDoubleQuoted(contentStart: Int, scanner: MiniTOMLScanner) -> MiniTOML.Value {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(end - contentStart)
            if contentStart < pos { bytes.append(contentsOf: buf[contentStart..<pos]) }
            var escaped = false
            while pos < end {
                let b = buf[pos]; pos += 1
                if escaped {
                    bytes.append(b)
                    if b >= 0x80 || (pos < end && buf[pos] >= 0x80) {
                        return readEscapedFallback(from: contentStart, scanner: scanner)
                    }
                    escaped = false; continue
                }
                if b == 0x5C { escaped = true; continue }
                if b == 0x22 { return .string(String(decoding: bytes, as: UTF8.self)) }
                bytes.append(b)
            }
            return .other
        }

        private mutating func readEscapedFallback(from contentStart: Int, scanner: MiniTOMLScanner) -> MiniTOML.Value {
            let tail = scanner.lines.decodeSlice(buf, start: contentStart, end: end)
            var result = "", escaped = false, idx = tail.startIndex
            while idx < tail.endIndex {
                let ch = tail[idx]; idx = tail.index(after: idx)
                if escaped { result.append(ch); escaped = false; continue }
                if ch == "\\" { escaped = true; continue }
                if ch == "\"" {
                    pos = contentStart + tail.utf8.distance(from: tail.startIndex, to: idx)
                    return .string(result)
                }
                result.append(ch)
            }
            pos = end
            return .other
        }

        mutating func skipArray() {
            var depth = 0, quote: UInt8 = 0, escaped = false
            while pos < end {
                let b = buf[pos]; pos += 1
                if quote != 0 {
                    if escaped { escaped = false }
                    else if b == 0x5C && quote == 0x22 { escaped = true }
                    else if b == quote { quote = 0 }
                } else if b == 0x22 || b == 0x27 { quote = b }
                else if b == 0x5B { depth += 1 }
                else if b == 0x5D { depth -= 1; if depth == 0 { return } }
            }
        }
    }
}
