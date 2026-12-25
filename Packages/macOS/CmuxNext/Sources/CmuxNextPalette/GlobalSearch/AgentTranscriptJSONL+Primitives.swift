import Foundation

extension AgentTranscriptJSONL.Scanner {
    @inline(__always)
    nonisolated mutating func skipWS() {
        while pos < length {
            let b = base[pos]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { pos += 1 } else { break }
        }
    }

    nonisolated mutating func parseObject(depth: Int, _ onField: (inout AgentTranscriptJSONL.Scanner, Slice) -> Bool) -> Bool {
        skipWS()
        guard pos < length, base[pos] == 0x7B else { return false }
        pos += 1
        skipWS()
        if pos < length, base[pos] == 0x7D { pos += 1; return true }
        while pos < length {
            guard let key = scanKeySlice() else { return false }
            skipWS()
            guard pos < length, base[pos] == 0x3A else { return false }
            pos += 1
            skipWS()
            guard onField(&self, key) else { return false }
            let next = advanceObjectSeparator()
            if next == 1 { continue }
            return next == 0
        }
        return false
    }

    nonisolated mutating func matchEnumOrSkip(depth: Int, _ a: StaticString, _ b: StaticString?) -> Bool? {
        if let val = scanShortASCIIString() {
            if val.equals(a) { return true }
            if let b, val.equals(b) { return true }
            return false
        }
        if needsFallback { return nil }
        return skipValue(depth: depth) ? false : nil
    }

    nonisolated mutating func scanKeySlice() -> Slice? {
        guard pos < length, base[pos] == 0x22 else { return nil }
        pos += 1
        let start = pos
        while pos < length {
            let b = base[pos]
            if b == 0x22 { let s = Slice(base: base, start: start, count: pos - start); pos += 1; return s }
            if b == 0x5C { needsFallback = true; return nil }
            if b < 0x20 { return nil }
            if b >= 0x80 { guard validateUTF8Char() else { return nil }; continue }
            pos += 1
        }
        return nil
    }

    nonisolated mutating func scanShortASCIIString() -> Slice? {
        guard pos < length, base[pos] == 0x22 else { return nil }
        let saved = pos
        pos += 1
        let start = pos
        while pos < length {
            let b = base[pos]
            if b == 0x22 { let s = Slice(base: base, start: start, count: pos - start); pos += 1; return s }
            if b == 0x5C { pos = saved; needsFallback = true; return nil }
            if b < 0x20 || b >= 0x80 { pos = saved; return nil }
            pos += 1
        }
        pos = saved
        return nil
    }

    nonisolated mutating func decodeString() -> String? {
        guard pos < length, base[pos] == 0x22 else { return nil }
        pos += 1
        let start = pos
        while pos < length {
            let b = base[pos]
            if b == 0x22 {
                let s = String(decoding: UnsafeBufferPointer(start: base + start, count: pos - start), as: UTF8.self)
                pos += 1
                return s
            }
            if b == 0x5C { break }
            if b < 0x20 { return nil }
            if b >= 0x80 { guard validateUTF8Char() else { return nil }; continue }
            pos += 1
        }
        guard pos < length else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity((pos - start) + 32)
        if pos > start { out.append(contentsOf: UnsafeBufferPointer(start: base + start, count: pos - start)) }
        while pos < length {
            let b = base[pos]
            if b == 0x22 { pos += 1; return String(decoding: out, as: UTF8.self) }
            if b == 0x5C {
                pos += 1
                guard pos < length else { return nil }
                let esc = base[pos]; pos += 1
                switch esc {
                case 0x22: out.append(0x22)
                case 0x5C: out.append(0x5C)
                case 0x2F: out.append(0x2F)
                case 0x62: out.append(0x08)
                case 0x66: out.append(0x0C)
                case 0x6E: out.append(0x0A)
                case 0x72: out.append(0x0D)
                case 0x74: out.append(0x09)
                case 0x75:
                    guard let u1 = readHex4() else { return nil }
                    var scalarValue = UInt32(u1)
                    if u1 >= 0xD800 && u1 <= 0xDBFF {
                        guard pos + 6 <= length, base[pos] == 0x5C, base[pos + 1] == 0x75 else { needsFallback = true; return nil }
                        pos += 2
                        guard let u2 = readHex4(), u2 >= 0xDC00 && u2 <= 0xDFFF else { needsFallback = true; return nil }
                        scalarValue = 0x10000 + ((UInt32(u1 - 0xD800) << 10) | UInt32(u2 - 0xDC00))
                    } else if u1 >= 0xDC00 && u1 <= 0xDFFF { needsFallback = true; return nil }
                    guard let scalar = UnicodeScalar(scalarValue) else { return nil }
                    for byte in scalar.utf8 { out.append(byte) }
                default: return nil
                }
                continue
            }
            if b < 0x20 { return nil }
            if b >= 0x80 {
                let s = pos
                guard validateUTF8Char() else { return nil }
                out.append(contentsOf: UnsafeBufferPointer(start: base + s, count: pos - s))
                continue
            }
            let runStart = pos; pos += 1
            while pos < length {
                let c = base[pos]
                if c == 0x22 || c == 0x5C || c < 0x20 || c >= 0x80 { break }
                pos += 1
            }
            out.append(contentsOf: UnsafeBufferPointer(start: base + runStart, count: pos - runStart))
        }
        return nil
    }

    nonisolated mutating func skipValue(depth: Int) -> Bool {
        guard depth <= Self.maxDepth else { needsFallback = true; return false }
        skipWS()
        guard pos < length else { return false }
        switch base[pos] {
        case 0x22: return skipString()
        case 0x7B: return skipObject(depth: depth + 1)
        case 0x5B: return skipArray(depth: depth + 1)
        case 0x74: return consume4(0x74, 0x72, 0x75, 0x65)
        case 0x66: return consume5(0x66, 0x61, 0x6C, 0x73, 0x65)
        case 0x6E: return consume4(0x6E, 0x75, 0x6C, 0x6C)
        case 0x2D, 0x30...0x39: return skipNumber()
        default: return false
        }
    }

    private nonisolated mutating func skipString() -> Bool {
        guard pos < length, base[pos] == 0x22 else { return false }
        pos += 1
        while pos < length {
            let b = base[pos]
            if b == 0x22 { pos += 1; return true }
            if b == 0x5C {
                pos += 1
                guard pos < length else { return false }
                let esc = base[pos]; pos += 1
                switch esc {
                case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74: break
                case 0x75:
                    guard let u1 = readHex4() else { return false }
                    if u1 >= 0xD800 && u1 <= 0xDFFF {
                        if u1 <= 0xDBFF, pos + 6 <= length, base[pos] == 0x5C, base[pos + 1] == 0x75 {
                            pos += 2
                            guard let u2 = readHex4(), u2 >= 0xDC00 && u2 <= 0xDFFF else { needsFallback = true; return false }
                        } else { needsFallback = true; return false }
                    }
                default: return false
                }
                continue
            }
            if b < 0x20 { return false }
            if b >= 0x80 { guard validateUTF8Char() else { return false }; continue }
            pos += 1
        }
        return false
    }

    private nonisolated mutating func skipObject(depth: Int) -> Bool {
        pos += 1; skipWS()
        if pos < length, base[pos] == 0x7D { pos += 1; return true }
        while pos < length {
            guard skipString() else { return false }
            skipWS()
            guard pos < length, base[pos] == 0x3A else { return false }
            pos += 1
            guard skipValue(depth: depth) else { return false }
            let next = advanceObjectSeparator()
            if next == 1 { continue }
            return next == 0
        }
        return false
    }

    private nonisolated mutating func skipArray(depth: Int) -> Bool {
        pos += 1; skipWS()
        if pos < length, base[pos] == 0x5D { pos += 1; return true }
        while pos < length {
            guard skipValue(depth: depth) else { return false }
            skipWS()
            guard pos < length else { return false }
            let b = base[pos]
            if b == 0x2C { pos += 1; continue }
            if b == 0x5D { pos += 1; return true }
            return false
        }
        return false
    }

    private nonisolated mutating func skipNumber() -> Bool {
        if pos < length, base[pos] == 0x2D { pos += 1 }
        guard pos < length else { return false }
        let first = base[pos]
        if first == 0x30 { pos += 1 }
        else if first >= 0x31 && first <= 0x39 {
            pos += 1
            while pos < length, base[pos] >= 0x30 && base[pos] <= 0x39 { pos += 1 }
        } else { return false }
        if pos < length, base[pos] == 0x2E {
            pos += 1
            guard pos < length, base[pos] >= 0x30 && base[pos] <= 0x39 else { return false }
            while pos < length, base[pos] >= 0x30 && base[pos] <= 0x39 { pos += 1 }
        }
        if pos < length, base[pos] == 0x65 || base[pos] == 0x45 {
            pos += 1
            if pos < length, base[pos] == 0x2B || base[pos] == 0x2D { pos += 1 }
            guard pos < length, base[pos] >= 0x30 && base[pos] <= 0x39 else { return false }
            while pos < length, base[pos] >= 0x30 && base[pos] <= 0x39 { pos += 1 }
        }
        return true
    }

    @inline(__always)
    private nonisolated mutating func advanceObjectSeparator() -> Int {
        skipWS()
        guard pos < length else { return -1 }
        let b = base[pos]
        if b == 0x2C { pos += 1; skipWS(); return 1 }
        if b == 0x7D { pos += 1; return 0 }
        return -1
    }

    @inline(__always)
    nonisolated mutating func consume4(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) -> Bool {
        guard pos + 4 <= length, base[pos] == b0, base[pos + 1] == b1, base[pos + 2] == b2, base[pos + 3] == b3 else { return false }
        pos += 4; return true
    }

    @inline(__always)
    nonisolated mutating func consume5(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8, _ b4: UInt8) -> Bool {
        guard pos + 5 <= length, base[pos] == b0, base[pos + 1] == b1, base[pos + 2] == b2, base[pos + 3] == b3, base[pos + 4] == b4 else { return false }
        pos += 5; return true
    }

    @inline(__always)
    private nonisolated mutating func readHex4() -> UInt16? {
        guard pos + 4 <= length else { return nil }
        var value: UInt16 = 0
        for i in 0..<4 {
            let b = base[pos + i]
            let d: UInt16
            if b >= 0x30 && b <= 0x39 { d = UInt16(b - 0x30) }
            else if b >= 0x61 && b <= 0x66 { d = UInt16(b - 0x61 + 10) }
            else if b >= 0x41 && b <= 0x46 { d = UInt16(b - 0x41 + 10) }
            else { return nil }
            value = (value << 4) | d
        }
        pos += 4; return value
    }

    @inline(__always)
    private nonisolated mutating func validateUTF8Char() -> Bool {
        let b0 = base[pos]
        if b0 >= 0xC2 && b0 <= 0xDF {
            guard pos + 1 < length, (base[pos + 1] & 0xC0) == 0x80 else { return false }
            pos += 2; return true
        } else if b0 >= 0xE0 && b0 <= 0xEF {
            guard pos + 2 < length else { return false }
            let b1 = base[pos + 1], b2 = base[pos + 2]
            guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return false }
            if (b0 == 0xE0 && b1 < 0xA0) || (b0 == 0xED && b1 >= 0xA0) { return false }
            pos += 3; return true
        } else if b0 >= 0xF0 && b0 <= 0xF4 {
            guard pos + 3 < length else { return false }
            let b1 = base[pos + 1], b2 = base[pos + 2], b3 = base[pos + 3]
            guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return false }
            if (b0 == 0xF0 && b1 < 0x90) || (b0 == 0xF4 && b1 >= 0x90) { return false }
            pos += 4; return true
        }
        return false
    }
}
