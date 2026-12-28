import Foundation

/// Pure-Swift RFC 8259 UTF-8 JSON scanners for hot browser wire formats (OpenSearch remote
/// suggestions and CEF DevTools small replies), avoiding `JSONSerialization` and ObjC collection
/// bridging on valid UTF-8 inputs.
nonisolated enum BrowserJSONFastScan {
    private struct Cursor {
        let buf: UnsafeBufferPointer<UInt8>
        var pos: Int = 0

        @inline(__always)
        mutating func skipWS() {
            let n = buf.count
            while pos < n {
                let b = buf[pos]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { pos += 1 } else { break }
            }
        }

        @inline(__always)
        func peek() -> UInt8? { pos < buf.count ? buf[pos] : nil }

        mutating func readString() -> String? {
            let n = buf.count
            guard pos < n, buf[pos] == 0x22 else { return nil }
            pos += 1
            let start = pos
            var hasEscape = false
            while pos < n {
                let b = buf[pos]
                if b == 0x22 {
                    let end = pos
                    pos += 1
                    if !hasEscape { return isValidUTF8(buf, start: start, end: end) ? String(decoding: UnsafeBufferPointer(rebasing: buf[start..<end]), as: UTF8.self) : nil }
                    return decodeEscaped(start: start, end: end)
                }
                if b == 0x5C { hasEscape = true; pos += 2; if pos > n { return nil }; continue }
                if b < 0x20 { return nil }
                pos += 1
            }
            return nil
        }

        mutating func matchKey(_ literal: StaticString) -> (matched: Bool, valid: Bool) {
            let n = buf.count
            guard pos < n, buf[pos] == 0x22 else { return (false, false) }
            let start = pos + 1
            var i = start
            var hasEscape = false
            while i < n {
                let b = buf[i]
                if b == 0x22 {
                    if !hasEscape {
                        let len = i - start
                        var matched = len == literal.utf8CodeUnitCount
                        if matched {
                            let ptr = literal.utf8Start
                            for k in 0..<len where buf[start + k] != ptr[k] { matched = false; break }
                        }
                        if !matched && !isValidUTF8(buf, start: start, end: i) { return (false, false) }
                        pos = i + 1
                        return (matched, true)
                    }
                    guard let decoded = readString() else { return (false, false) }
                    return (decoded == literal.description, true)
                }
                if b == 0x5C { hasEscape = true; i += 2; if i > n { return (false, false) }; continue }
                if b < 0x20 { return (false, false) }
                i += 1
            }
            return (false, false)
        }

        mutating func skipValue(depth: Int = 0) -> Bool {
            guard depth < 64 else { return false }
            skipWS()
            guard let b = peek() else { return false }
            switch b {
            case 0x22: return skipString()
            case 0x7B:
                pos += 1; skipWS()
                if peek() == 0x7D { pos += 1; return true }
                while pos < buf.count {
                    skipWS()
                    guard skipString() else { return false }
                    skipWS()
                    guard peek() == 0x3A else { return false }
                    pos += 1
                    guard skipValue(depth: depth + 1) else { return false }
                    skipWS()
                    guard let sep = peek() else { return false }
                    if sep == 0x2C { pos += 1; continue }
                    if sep == 0x7D { pos += 1; return true }
                    return false
                }
                return false
            case 0x5B:
                pos += 1; skipWS()
                if peek() == 0x5D { pos += 1; return true }
                while pos < buf.count {
                    guard skipValue(depth: depth + 1) else { return false }
                    skipWS()
                    guard let sep = peek() else { return false }
                    if sep == 0x2C { pos += 1; continue }
                    if sep == 0x5D { pos += 1; return true }
                    return false
                }
                return false
            case 0x74: return consume("true")
            case 0x66: return consume("false")
            case 0x6E: return consume("null")
            case 0x2D, 0x30...0x39: return skipNumber()
            default: return false
            }
        }

        mutating func skipString() -> Bool {
            let n = buf.count
            guard pos < n, buf[pos] == 0x22 else { return false }
            pos += 1
            let start = pos
            var hasEscape = false
            while pos < n {
                let b = buf[pos]
                if b == 0x22 {
                    let end = pos; pos += 1
                    return !hasEscape ? isValidUTF8(buf, start: start, end: end) : decodeEscaped(start: start, end: end, emit: false) != nil
                }
                if b == 0x5C { hasEscape = true; pos += 2; if pos > n { return false }; continue }
                if b < 0x20 { return false }
                pos += 1
            }
            return false
        }

        private mutating func consume(_ lit: StaticString) -> Bool {
            let len = lit.utf8CodeUnitCount
            guard pos + len <= buf.count else { return false }
            let ptr = lit.utf8Start
            for i in 0..<len where buf[pos + i] != ptr[i] { return false }
            pos += len
            return true
        }

        mutating func skipNumber() -> Bool {
            let n = buf.count
            if pos < n && buf[pos] == 0x2D { pos += 1 }
            guard pos < n else { return false }
            if buf[pos] == 0x30 {
                pos += 1
                if pos < n && BrowserUTF8FastPaths.isDigit(buf[pos]) { return false }
            } else if buf[pos] >= 0x31 && buf[pos] <= 0x39 {
                pos += 1
                while pos < n && BrowserUTF8FastPaths.isDigit(buf[pos]) { pos += 1 }
            } else { return false }
            if pos < n && buf[pos] == 0x2E {
                pos += 1
                guard pos < n && BrowserUTF8FastPaths.isDigit(buf[pos]) else { return false }
                while pos < n && BrowserUTF8FastPaths.isDigit(buf[pos]) { pos += 1 }
            }
            if pos < n && (buf[pos] == 0x65 || buf[pos] == 0x45) {
                pos += 1
                if pos < n && (buf[pos] == 0x2B || buf[pos] == 0x2D) { pos += 1 }
                guard pos < n && BrowserUTF8FastPaths.isDigit(buf[pos]) else { return false }
                while pos < n && BrowserUTF8FastPaths.isDigit(buf[pos]) { pos += 1 }
            }
            return true
        }

        mutating func readStrictInteger() -> Int? {
            skipWS()
            let start = pos, n = buf.count
            if pos < n && buf[pos] == 0x2D { pos += 1 }
            guard pos < n else { return nil }
            if buf[pos] == 0x30 {
                pos += 1
                if pos < n && BrowserUTF8FastPaths.isDigit(buf[pos]) { return nil }
            } else if buf[pos] >= 0x31 && buf[pos] <= 0x39 {
                pos += 1
                while pos < n && BrowserUTF8FastPaths.isDigit(buf[pos]) { pos += 1 }
            } else { return nil }
            if pos < n && (buf[pos] == 0x2E || buf[pos] == 0x65 || buf[pos] == 0x45) { return nil }
            return BrowserUTF8FastPaths.parseSignedASCIIDecimalInt(buf, start: start, end: pos)
        }

        private func decodeEscaped(start: Int, end: Int, emit: Bool = true) -> String? {
            var out: [UInt8] = []
            if emit { out.reserveCapacity(end - start) }
            var i = start
            while i < end {
                let b = buf[i]
                if b != 0x5C {
                    if b < 0x80 {
                        if emit { out.append(b) }
                        i += 1
                    } else {
                        let s = i
                        while i < end && buf[i] != 0x5C && buf[i] >= 0x80 { i += 1 }
                        guard isValidUTF8(buf, start: s, end: i) else { return nil }
                        if emit { out.append(contentsOf: buf[s..<i]) }
                    }
                    continue
                }
                i += 1
                guard i < end else { return nil }
                switch buf[i] {
                case 0x22: if emit { out.append(0x22) }; i += 1
                case 0x5C: if emit { out.append(0x5C) }; i += 1
                case 0x2F: if emit { out.append(0x2F) }; i += 1
                case 0x62: if emit { out.append(0x08) }; i += 1
                case 0x66: if emit { out.append(0x0C) }; i += 1
                case 0x6E: if emit { out.append(0x0A) }; i += 1
                case 0x72: if emit { out.append(0x0D) }; i += 1
                case 0x74: if emit { out.append(0x09) }; i += 1
                case 0x75:
                    i += 1
                    guard let u1 = readHex4(at: i, end: end) else { return nil }
                    i += 4
                    let sv: UInt32
                    if (0xD800...0xDBFF).contains(u1) {
                        guard i + 6 <= end, buf[i] == 0x5C, buf[i + 1] == 0x75,
                              let u2 = readHex4(at: i + 2, end: end), (0xDC00...0xDFFF).contains(u2) else { return nil }
                        i += 6
                        sv = 0x10000 + ((UInt32(u1) - 0xD800) << 10) + (UInt32(u2) - 0xDC00)
                    } else if (0xDC00...0xDFFF).contains(u1) { return nil } else { sv = UInt32(u1) }
                    guard let scalar = Unicode.Scalar(sv) else { return nil }
                    if emit { for byte in scalar.utf8 { out.append(byte) } }
                default: return nil
                }
            }
            return emit ? String(decoding: out, as: UTF8.self) : ""
        }

        private func readHex4(at idx: Int, end: Int) -> UInt16? {
            guard idx + 4 <= end,
                  let h0 = BrowserUTF8FastPaths.hexValue(buf[idx]), let h1 = BrowserUTF8FastPaths.hexValue(buf[idx + 1]),
                  let h2 = BrowserUTF8FastPaths.hexValue(buf[idx + 2]), let h3 = BrowserUTF8FastPaths.hexValue(buf[idx + 3]) else { return nil }
            return (UInt16(h0) << 12) | (UInt16(h1) << 8) | (UInt16(h2) << 4) | UInt16(h3)
        }
    }

    private static func isValidUTF8(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        var i = start
        while i < end {
            let b0 = buf[i]
            if b0 < 0x80 { i += 1; continue }
            if b0 >= 0xC2 && b0 <= 0xDF {
                guard i + 1 < end, (buf[i + 1] & 0xC0) == 0x80 else { return false }; i += 2
            } else if b0 >= 0xE0 && b0 <= 0xEF {
                guard i + 2 < end else { return false }
                let b1 = buf[i + 1], b2 = buf[i + 2]
                guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return false }
                if (b0 == 0xE0 && b1 < 0xA0) || (b0 == 0xED && b1 >= 0xA0) { return false }
                i += 3
            } else if b0 >= 0xF0 && b0 <= 0xF4 {
                guard i + 3 < end else { return false }
                let b1 = buf[i + 1], b2 = buf[i + 2], b3 = buf[i + 3]
                guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return false }
                if (b0 == 0xF0 && b1 < 0x90) || (b0 == 0xF4 && b1 >= 0x90) { return false }
                i += 4
            } else { return false }
        }
        return true
    }

    /// Scans an object starting at `{`, invoking `onMatch` whenever `key` appears (last key wins).
    private static func scanObject<T>(_ c: inout Cursor, key: StaticString,
                                      onMatch: (inout Cursor) -> T??) -> T?? {
        guard c.peek() == 0x7B else { return nil }
        c.pos += 1; c.skipWS()
        if c.peek() == 0x7D { c.pos += 1; return .some(nil) }
        var found: T?
        var seenMatch = false
        while c.pos < c.buf.count {
            c.skipWS()
            let k = c.matchKey(key)
            guard k.valid else { return nil }
            c.skipWS()
            guard c.peek() == 0x3A else { return nil }
            c.pos += 1; c.skipWS()
            if k.matched {
                if seenMatch { return nil }
                guard let parsed = onMatch(&c) else { return nil }
                found = parsed
                seenMatch = true
            } else {
                guard c.skipValue() else { return nil }
            }
            c.skipWS()
            guard let sep = c.peek() else { return nil }
            if sep == 0x2C { c.pos += 1; continue }
            if sep == 0x7D { c.pos += 1; return .some(found) }
            return nil
        }
        return nil
    }

    /// Parses OpenSearch `[query, [s1, s2, ...], ...]` from strict UTF-8 JSON bytes.
    static func openSearchSuggestions(_ data: Data) -> [String]? {
        data.withUnsafeBytes { raw -> [String]? in
            let buf = raw.bindMemory(to: UInt8.self)
            var c = Cursor(buf: buf)
            c.skipWS()
            guard c.peek() == 0x5B else { return nil }
            c.pos += 1; c.skipWS()
            if c.peek() == 0x5D { c.pos += 1; c.skipWS(); return c.pos == buf.count ? [] : nil }
            guard c.skipValue() else { return nil }
            c.skipWS()
            if c.peek() == 0x5D { c.pos += 1; c.skipWS(); return c.pos == buf.count ? [] : nil }
            guard c.peek() == 0x2C else { return nil }
            c.pos += 1; c.skipWS()
            var suggestions: [String] = []
            if c.peek() == 0x5B {
                c.pos += 1; c.skipWS()
                if c.peek() == 0x5D {
                    c.pos += 1
                } else {
                    while c.pos < c.buf.count {
                        c.skipWS()
                        if c.peek() == 0x22 {
                            guard let s = c.readString() else { return nil }
                            suggestions.append(s)
                        } else {
                            guard c.skipValue() else { return nil }
                        }
                        c.skipWS()
                        guard let sep = c.peek() else { return nil }
                        if sep == 0x2C { c.pos += 1; continue }
                        if sep == 0x5D { c.pos += 1; break }
                        return nil
                    }
                    guard c.pos > 0 && buf[c.pos - 1] == 0x5D else { return nil }
                }
            } else {
                guard c.skipValue() else { return nil }
            }
            c.skipWS()
            while c.peek() == 0x2C {
                c.pos += 1
                guard c.skipValue() else { return nil }
                c.skipWS()
            }
            guard c.peek() == 0x5D else { return nil }
            c.pos += 1; c.skipWS()
            return c.pos == buf.count ? suggestions : nil
        }
    }

    /// Extracts `frameTree.frame.id` from a `Page.getFrameTree` JSON object without `JSONSerialization`.
    static func devToolsMainFrameID(_ json: String) -> String?? {
        json.utf8.withContiguousStorageIfAvailable { buf -> String?? in
            var c = Cursor(buf: buf)
            c.skipWS()
            guard let res: String? = scanObject(&c, key: "frameTree", onMatch: { c in
                guard c.peek() == 0x7B else { return c.skipValue() ? .some(nil) : nil }
                return scanObject(&c, key: "frame") { c in
                    guard c.peek() == 0x7B else { return c.skipValue() ? .some(nil) : nil }
                    return scanObject(&c, key: "id") { c in
                        if c.peek() == 0x22 { return c.readString().map { .some($0) } }
                        return c.skipValue() ? .some(nil) : nil
                    }
                }
            }) else { return nil }
            c.skipWS()
            return c.pos == buf.count ? .some(res) : nil
        } ?? nil
    }

    /// Extracts top-level `executionContextId` integer from a `Page.createIsolatedWorld` JSON reply.
    static func devToolsExecutionContextID(_ json: String) -> Int?? {
        json.utf8.withContiguousStorageIfAvailable { buf -> Int?? in
            var c = Cursor(buf: buf)
            c.skipWS()
            guard let res: Int? = scanObject(&c, key: "executionContextId", onMatch: { c in
                if let intVal = c.readStrictInteger() { return .some(intVal) }
                if c.peek() == 0x6E || c.peek() == 0x22 || c.peek() == 0x7B || c.peek() == 0x5B {
                    return c.skipValue() ? .some(nil) : nil
                }
                return nil
            }) else { return nil }
            c.skipWS()
            return c.pos == buf.count ? .some(res) : nil
        } ?? nil
    }
}
