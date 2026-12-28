import Foundation

nonisolated extension DiffPatchManifestScanner.Cursor {
    mutating func scanStringSlice() -> DiffPatchManifestScanner.StringSlice? {
        guard pos < count, bytes[pos] == 0x22 else { return nil }
        pos &+= 1
        let start = pos
        var hasEscape = false
        while pos < count {
            let b = bytes[pos]
            if b == 0x22 {
                let end = pos
                pos &+= 1
                return DiffPatchManifestScanner.StringSlice(start: start, end: end, hasEscape: hasEscape)
            }
            if b == 0x5C {
                hasEscape = true
                pos &+= 1
                guard pos < count else { return nil }
                switch bytes[pos] {
                case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                    pos &+= 1
                case 0x75:
                    guard let unit = parseHex4(at: pos &+ 1) else { return nil }
                    pos &+= 5
                    if unit >= 0xD800 && unit <= 0xDBFF {
                        guard pos &+ 5 < count, bytes[pos] == 0x5C, bytes[pos &+ 1] == 0x75,
                              let low = parseHex4(at: pos &+ 2), low >= 0xDC00 && low <= 0xDFFF else { return nil }
                        pos &+= 6
                    } else if unit >= 0xDC00 && unit <= 0xDFFF {
                        return nil
                    }
                default:
                    return nil
                }
            } else if b < 0x20 {
                return nil
            } else if b < 0x80 {
                pos &+= 1
            } else {
                guard validateUTF8Char() else { return nil }
            }
        }
        return nil
    }

    private mutating func validateUTF8Char() -> Bool {
        let b0 = bytes[pos]
        if b0 >= 0xC2 && b0 <= 0xDF {
            guard pos &+ 1 < count, (bytes[pos &+ 1] & 0xC0) == 0x80 else { return false }
            pos &+= 2
            return true
        }
        if b0 >= 0xE0 && b0 <= 0xEF {
            guard pos &+ 2 < count else { return false }
            let b1 = bytes[pos &+ 1], b2 = bytes[pos &+ 2]
            guard (b2 & 0xC0) == 0x80 else { return false }
            if b0 == 0xE0 { guard b1 >= 0xA0 && b1 <= 0xBF else { return false } }
            else if b0 == 0xED { guard b1 >= 0x80 && b1 <= 0x9F else { return false } }
            else { guard (b1 & 0xC0) == 0x80 else { return false } }
            pos &+= 3
            return true
        }
        if b0 >= 0xF0 && b0 <= 0xF4 {
            guard pos &+ 3 < count else { return false }
            let b1 = bytes[pos &+ 1], b2 = bytes[pos &+ 2], b3 = bytes[pos &+ 3]
            guard (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80 else { return false }
            if b0 == 0xF0 { guard b1 >= 0x90 && b1 <= 0xBF else { return false } }
            else if b0 == 0xF4 { guard b1 >= 0x80 && b1 <= 0x8F else { return false } }
            else { guard (b1 & 0xC0) == 0x80 else { return false } }
            pos &+= 4
            return true
        }
        return false
    }

    mutating func skipValue(depth: Int) -> Bool {
        guard depth <= Self.maxDepth, pos < count else { return false }
        switch bytes[pos] {
        case 0x22:
            return scanStringSlice() != nil
        case 0x7B:
            pos &+= 1
            skipWS()
            if pos < count && bytes[pos] == 0x7D { pos &+= 1; return true }
            while pos < count {
                guard scanStringSlice() != nil else { return false }
                skipWS()
                guard pos < count, bytes[pos] == 0x3A else { return false }
                pos &+= 1
                skipWS()
                guard skipValue(depth: depth &+ 1) else { return false }
                skipWS()
                guard pos < count else { return false }
                if bytes[pos] == 0x2C { pos &+= 1; skipWS(); continue }
                if bytes[pos] == 0x7D { pos &+= 1; return true }
                return false
            }
            return false
        case 0x5B:
            pos &+= 1
            skipWS()
            if pos < count && bytes[pos] == 0x5D { pos &+= 1; return true }
            while pos < count {
                guard skipValue(depth: depth &+ 1) else { return false }
                skipWS()
                guard pos < count else { return false }
                if bytes[pos] == 0x2C { pos &+= 1; skipWS(); continue }
                if bytes[pos] == 0x5D { pos &+= 1; return true }
                return false
            }
            return false
        case 0x74:
            guard pos &+ 3 < count, bytes[pos &+ 1] == 0x72, bytes[pos &+ 2] == 0x75, bytes[pos &+ 3] == 0x65 else { return false }
            pos &+= 4
            return true
        case 0x66:
            guard pos &+ 4 < count, bytes[pos &+ 1] == 0x61, bytes[pos &+ 2] == 0x6C, bytes[pos &+ 3] == 0x73, bytes[pos &+ 4] == 0x65 else { return false }
            pos &+= 5
            return true
        case 0x6E:
            guard pos &+ 3 < count, bytes[pos &+ 1] == 0x75, bytes[pos &+ 2] == 0x6C, bytes[pos &+ 3] == 0x6C else { return false }
            pos &+= 4
            return true
        case 0x2D, 0x30...0x39:
            return skipNumber()
        default:
            return false
        }
    }

    private mutating func skipNumber() -> Bool {
        if bytes[pos] == 0x2D { pos &+= 1 }
        guard pos < count else { return false }
        if bytes[pos] == 0x30 {
            pos &+= 1
        } else if bytes[pos] >= 0x31 && bytes[pos] <= 0x39 {
            pos &+= 1
            while pos < count && bytes[pos] >= 0x30 && bytes[pos] <= 0x39 { pos &+= 1 }
        } else {
            return false
        }
        if pos < count && bytes[pos] == 0x2E {
            pos &+= 1
            guard pos < count && bytes[pos] >= 0x30 && bytes[pos] <= 0x39 else { return false }
            while pos < count && bytes[pos] >= 0x30 && bytes[pos] <= 0x39 { pos &+= 1 }
        }
        if pos < count && (bytes[pos] == 0x65 || bytes[pos] == 0x45) {
            pos &+= 1
            if pos < count && (bytes[pos] == 0x2B || bytes[pos] == 0x2D) { pos &+= 1 }
            guard pos < count && bytes[pos] >= 0x30 && bytes[pos] <= 0x39 else { return false }
            while pos < count && bytes[pos] >= 0x30 && bytes[pos] <= 0x39 { pos &+= 1 }
        }
        return true
    }

    private func parseHex4(at start: Int) -> UInt32? {
        guard start &+ 3 < count else { return nil }
        var value: UInt32 = 0
        for offset in 0..<4 {
            let b = bytes[start &+ offset]
            let nibble: UInt32
            if b >= 0x30 && b <= 0x39 { nibble = UInt32(b &- 0x30) }
            else if b >= 0x61 && b <= 0x66 { nibble = UInt32(b &- 0x61 &+ 10) }
            else if b >= 0x41 && b <= 0x46 { nibble = UInt32(b &- 0x41 &+ 10) }
            else { return nil }
            value = (value << 4) | nibble
        }
        return value
    }

    func equalsASCII(_ slice: DiffPatchManifestScanner.StringSlice, _ literal: StaticString) -> Bool {
        if !slice.hasEscape {
            return literal.withUTF8Buffer { lit in
                guard slice.end &- slice.start == lit.count else { return false }
                for i in 0..<lit.count where bytes[slice.start &+ i] != lit[i] { return false }
                return true
            }
        }
        guard let decoded = decodeString(slice) else { return false }
        return literal.withUTF8Buffer { lit in
            var copy = decoded
            return copy.withUTF8 { d in
                guard d.count == lit.count else { return false }
                for i in 0..<lit.count where d[i] != lit[i] { return false }
                return true
            }
        }
    }

    func equalsUTF8(_ slice: DiffPatchManifestScanner.StringSlice, _ target: UnsafeBufferPointer<UInt8>) -> Bool {
        if !slice.hasEscape {
            guard slice.end &- slice.start == target.count else { return false }
            for i in 0..<target.count where bytes[slice.start &+ i] != target[i] { return false }
            return true
        }
        guard let decoded = decodeString(slice) else { return false }
        var copy = decoded
        return copy.withUTF8 { d in
            guard d.count == target.count else { return false }
            for i in 0..<target.count where d[i] != target[i] { return false }
            return true
        }
    }

    func decodeString(_ slice: DiffPatchManifestScanner.StringSlice) -> String? {
        if !slice.hasEscape {
            return String(decoding: bytes[slice.start..<slice.end], as: UTF8.self)
        }
        var out: [UInt8] = []
        out.reserveCapacity(slice.end &- slice.start)
        var i = slice.start
        while i < slice.end {
            let b = bytes[i]
            if b != 0x5C { out.append(b); i &+= 1; continue }
            i &+= 1
            switch bytes[i] {
            case 0x22: out.append(0x22); i &+= 1
            case 0x5C: out.append(0x5C); i &+= 1
            case 0x2F: out.append(0x2F); i &+= 1
            case 0x62: out.append(0x08); i &+= 1
            case 0x66: out.append(0x0C); i &+= 1
            case 0x6E: out.append(0x0A); i &+= 1
            case 0x72: out.append(0x0D); i &+= 1
            case 0x74: out.append(0x09); i &+= 1
            case 0x75:
                guard let u1 = parseHex4(at: i &+ 1) else { return nil }
                i &+= 5
                let scalarValue: UInt32
                if u1 >= 0xD800 && u1 <= 0xDBFF {
                    guard let u2 = parseHex4(at: i &+ 2) else { return nil }
                    i &+= 6
                    scalarValue = 0x10000 &+ ((u1 &- 0xD800) << 10) &+ (u2 &- 0xDC00)
                } else {
                    scalarValue = u1
                }
                guard let scalar = UnicodeScalar(scalarValue) else { return nil }
                for u in scalar.utf8 { out.append(u) }
            default:
                return nil
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}
