import Foundation

extension CallStackTreeFastParser.Parser {
    mutating func parseUnsignedField(_ out: inout UInt64?) -> Bool {
        guard pos < count else { return false }
        let b = base[pos]
        if b == 0x2D || (b >= 0x30 && b <= 0x39) {
            var dbl: Double?
            var u64: UInt64?
            guard parseNumberValue(doubleOut: &dbl, uintOut: &u64) else { return false }
            out = u64
            return true
        }
        if b == 0x74 {
            guard pos &+ 4 <= count, base[pos &+ 1] == 0x72, base[pos &+ 2] == 0x75, base[pos &+ 3] == 0x65 else { return false }
            pos &+= 4; out = 1; return true
        }
        if b == 0x66 {
            guard pos &+ 5 <= count, base[pos &+ 1] == 0x61, base[pos &+ 2] == 0x6C, base[pos &+ 3] == 0x73, base[pos &+ 4] == 0x65 else { return false }
            pos &+= 5; out = 0; return true
        }
        return skipValue()
    }

    mutating func parseNumberValue(doubleOut: inout Double?, uintOut: UnsafeMutablePointer<UInt64?>?) -> Bool {
        let start = pos
        let isNegative = base[pos] == 0x2D
        if isNegative { pos &+= 1; guard pos < count else { return false } }
        let first = base[pos]
        var acc: UInt64 = 0
        var intOverflow = false
        if first == 0x30 {
            pos &+= 1
        } else if first >= 0x31 && first <= 0x39 {
            acc = UInt64(first &- 0x30); pos &+= 1
            while pos < count && base[pos] >= 0x30 && base[pos] <= 0x39 {
                let (mul, o1) = acc.multipliedReportingOverflow(by: 10)
                let (sum, o2) = mul.addingReportingOverflow(UInt64(base[pos] &- 0x30))
                if o1 || o2 { intOverflow = true } else { acc = sum }
                pos &+= 1
            }
        } else { return false }
        var isFloat = false
        if pos < count && base[pos] == 0x2E {
            isFloat = true; pos &+= 1
            let fracStart = pos
            while pos < count && base[pos] >= 0x30 && base[pos] <= 0x39 { pos &+= 1 }
            guard pos > fracStart else { return false }
        }
        if pos < count && (base[pos] == 0x65 || base[pos] == 0x45) {
            isFloat = true; pos &+= 1
            if pos < count && (base[pos] == 0x2B || base[pos] == 0x2D) { pos &+= 1 }
            let expStart = pos
            while pos < count && base[pos] >= 0x30 && base[pos] <= 0x39 { pos &+= 1 }
            guard pos > expStart else { return false }
        }
        if !isFloat && !intOverflow {
            if !isNegative {
                let d = Double(acc); doubleOut = d
                if let uintOut, d < 1.8e19 { uintOut.pointee = acc }
            } else {
                doubleOut = -Double(acc)
                if let uintOut, acc == 0 { uintOut.pointee = 0 }
            }
            return true
        }
        let slice = UnsafeBufferPointer(start: base.advanced(by: start), count: pos &- start)
        guard let d = Double(String(decoding: slice, as: UTF8.self)), d.isFinite else { return false }
        doubleOut = d
        if let uintOut, d >= 0 && d < 1.8e19 { uintOut.pointee = UInt64(d) }
        return true
    }

    mutating func skipValue() -> Bool {
        guard pos < count else { return false }
        switch base[pos] {
        case 0x7B:
            depth &+= 1; guard depth <= CallStackTreeFastParser.maxDepth else { return false }; defer { depth &-= 1 }
            pos &+= 1; skipWhitespace(); guard pos < count else { return false }
            if base[pos] == 0x7D { pos &+= 1; return true }
            while pos < count {
                guard base[pos] == 0x22, scanStringSlice() != nil else { return false }
                skipWhitespace(); guard pos < count, base[pos] == 0x3A else { return false }
                pos &+= 1; skipWhitespace(); guard skipValue() else { return false }
                skipWhitespace(); guard pos < count else { return false }
                let sep = base[pos]
                if sep == 0x2C { pos &+= 1; skipWhitespace(); continue }
                if sep == 0x7D { pos &+= 1; return true }
                return false
            }
            return false
        case 0x5B:
            depth &+= 1; guard depth <= CallStackTreeFastParser.maxDepth else { return false }; defer { depth &-= 1 }
            pos &+= 1; skipWhitespace(); guard pos < count else { return false }
            if base[pos] == 0x5D { pos &+= 1; return true }
            while pos < count {
                guard skipValue() else { return false }
                skipWhitespace(); guard pos < count else { return false }
                let sep = base[pos]
                if sep == 0x2C { pos &+= 1; skipWhitespace(); continue }
                if sep == 0x5D { pos &+= 1; return true }
                return false
            }
            return false
        case 0x22: return scanStringSlice() != nil
        case 0x74:
            guard pos &+ 4 <= count, base[pos &+ 1] == 0x72, base[pos &+ 2] == 0x75, base[pos &+ 3] == 0x65 else { return false }
            pos &+= 4; return true
        case 0x66:
            guard pos &+ 5 <= count, base[pos &+ 1] == 0x61, base[pos &+ 2] == 0x6C, base[pos &+ 3] == 0x73, base[pos &+ 4] == 0x65 else { return false }
            pos &+= 5; return true
        case 0x6E:
            guard pos &+ 4 <= count, base[pos &+ 1] == 0x75, base[pos &+ 2] == 0x6C, base[pos &+ 3] == 0x6C else { return false }
            pos &+= 4; return true
        case 0x2D, 0x30...0x39:
            var unused: Double?; return parseNumberValue(doubleOut: &unused, uintOut: nil)
        default: return false
        }
    }

    mutating func scanStringSlice() -> CallStackTreeFastParser.SliceRef? {
        pos &+= 1
        let start = pos
        var hasEscape = false
        while pos < count {
            let b = base[pos]
            if b == 0x22 { let end = pos; pos &+= 1; return .init(start: start, end: end, hasEscape: hasEscape) }
            if b < 0x20 { return nil }
            if b == 0x5C {
                hasEscape = true
                guard skipEscape() else { return nil }
                continue
            }
            if b < 0x80 { pos &+= 1; continue }
            let len = HangReportFastScanners.validNonASCIIUTF8Length(base: base, pos: pos, count: count)
            guard len > 0 else { return nil }
            pos &+= len
        }
        return nil
    }

    private mutating func skipEscape() -> Bool {
        pos &+= 1
        guard pos < count else { return false }
        switch base[pos] {
        case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74: pos &+= 1; return true
        case 0x75:
            pos &+= 1
            guard let u1 = HangReportFastScanners.parseHex4(base: base, pos: pos, count: count) else { return false }
            pos &+= 4
            if u1 >= 0xD800 && u1 <= 0xDBFF {
                guard pos &+ 6 <= count, base[pos] == 0x5C, base[pos &+ 1] == 0x75 else { return false }
                pos &+= 2
                guard let u2 = HangReportFastScanners.parseHex4(base: base, pos: pos, count: count),
                      u2 >= 0xDC00 && u2 <= 0xDFFF else { return false }
                pos &+= 4; return true
            }
            return !(u1 >= 0xDC00 && u1 <= 0xDFFF)
        default: return false
        }
    }

    mutating func sliceEquals(_ slice: CallStackTreeFastParser.SliceRef, _ expected: StaticString) -> Bool {
        if !slice.hasEscape {
            let len = slice.end &- slice.start
            guard len == expected.utf8CodeUnitCount else { return false }
            return memcmp(base.advanced(by: slice.start), expected.utf8Start, len) == 0
        }
        return decodeSlice(slice) == String(describing: expected)
    }

    mutating func decodeSlice(_ slice: CallStackTreeFastParser.SliceRef) -> String {
        if !slice.hasEscape {
            return String(decoding: UnsafeBufferPointer(start: base.advanced(by: slice.start), count: slice.end &- slice.start), as: UTF8.self)
        }
        scratch.removeAll(keepingCapacity: true)
        var p = slice.start
        while p < slice.end {
            let b = base[p]
            if b != 0x5C { scratch.append(b); p &+= 1; continue }
            p &+= 1
            switch base[p] {
            case 0x22: scratch.append(0x22); p &+= 1
            case 0x5C: scratch.append(0x5C); p &+= 1
            case 0x2F: scratch.append(0x2F); p &+= 1
            case 0x62: scratch.append(0x08); p &+= 1
            case 0x66: scratch.append(0x0C); p &+= 1
            case 0x6E: scratch.append(0x0A); p &+= 1
            case 0x72: scratch.append(0x0D); p &+= 1
            case 0x74: scratch.append(0x09); p &+= 1
            case 0x75:
                p &+= 1
                let u1 = HangReportFastScanners.parseHex4(base: base, pos: p, count: slice.end) ?? 0
                p &+= 4
                let scalar: UInt32
                if u1 >= 0xD800 && u1 <= 0xDBFF {
                    p &+= 2
                    let u2 = HangReportFastScanners.parseHex4(base: base, pos: p, count: slice.end) ?? 0
                    p &+= 4
                    scalar = 0x10000 &+ ((u1 &- 0xD800) << 10) &+ (u2 &- 0xDC00)
                } else {
                    scalar = u1
                }
                HangReportFastScanners.appendUTF8(scalar: scalar, into: &scratch)
            default: p &+= 1
            }
        }
        return String(decoding: scratch, as: UTF8.self)
    }

    @inline(__always)
    mutating func skipWhitespace() {
        while pos < count {
            let b = base[pos]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { pos &+= 1 } else { break }
        }
    }
}
