import Foundation

/// Constructable UTF-8 byte validator and encoder shared by CmuxNextHangReports components.
nonisolated struct HangReportByteValidator: Sendable {
    /// 1 for bytes allowed in report strings and image names (`[A-Za-z0-9 ._+()-]`), else 0.
    private static let safeCharTable: [UInt8] = {
        var t = [UInt8](repeating: 0, count: 128)
        for b in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ._+()-".utf8 {
            t[Int(b)] = 1
        }
        return t
    }()

    /// 1 for bytes allowed in MetricKit signpost names (`[a-z0-9_.-]`), else 0.
    private static let signpostCharTable: [UInt8] = {
        var t = [UInt8](repeating: 0, count: 128)
        for b in "abcdefghijklmnopqrstuvwxyz0123456789_.-".utf8 {
            t[Int(b)] = 1
        }
        return t
    }()

    /// Hex nibble value (0...15) for ASCII hex digits, 0xFF otherwise.
    private static let hexValueTable: [UInt8] = {
        var t = [UInt8](repeating: 0xFF, count: 128)
        for b in UInt8(0x30)...UInt8(0x39) { t[Int(b)] = b - 0x30 }
        for b in UInt8(0x41)...UInt8(0x46) { t[Int(b)] = b - 0x41 + 10 }
        for b in UInt8(0x61)...UInt8(0x66) { t[Int(b)] = b - 0x61 + 10 }
        return t
    }()

    private static let hexUpperDigits: [UInt8] = Array("0123456789ABCDEF".utf8)

    init() {}

    @inline(__always)
    func isASCIIDigit(_ b: UInt8) -> Bool {
        b >= 0x30 && b <= 0x39
    }

    @inline(__always)
    func isSafeReportByte(_ b: UInt8) -> Bool {
        b < 128 && Self.safeCharTable[Int(b)] != 0
    }

    /// Parses 4 ASCII hex digits at `base[pos..<pos+4]`, returning nil if truncated or invalid.
    @inline(__always)
    func parseHex4(base: UnsafePointer<UInt8>, pos: Int, count: Int) -> UInt32? {
        guard pos &+ 4 <= count else { return nil }
        let table = Self.hexValueTable
        let b0 = base[pos], b1 = base[pos &+ 1], b2 = base[pos &+ 2], b3 = base[pos &+ 3]
        guard b0 < 128, b1 < 128, b2 < 128, b3 < 128 else { return nil }
        let v0 = table[Int(b0)], v1 = table[Int(b1)], v2 = table[Int(b2)], v3 = table[Int(b3)]
        guard v0 != 0xFF, v1 != 0xFF, v2 != 0xFF, v3 != 0xFF else { return nil }
        return (UInt32(v0) << 12) | (UInt32(v1) << 8) | (UInt32(v2) << 4) | UInt32(v3)
    }

    /// Validates a non-ASCII UTF-8 sequence at `base[pos]` and returns its byte length (2...4), or 0 if invalid.
    func validNonASCIIUTF8Length(base: UnsafePointer<UInt8>, pos: Int, count: Int) -> Int {
        let b0 = base[pos]
        if b0 >= 0xC2 && b0 <= 0xDF {
            guard pos &+ 2 <= count, (base[pos &+ 1] & 0xC0) == 0x80 else { return 0 }
            return 2
        }
        if b0 >= 0xE0 && b0 <= 0xEF {
            guard pos &+ 3 <= count else { return 0 }
            let b1 = base[pos &+ 1], b2 = base[pos &+ 2]
            guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return 0 }
            if b0 == 0xE0 && b1 < 0xA0 { return 0 }
            if b0 == 0xED && b1 >= 0xA0 { return 0 }
            return 3
        }
        if b0 >= 0xF0 && b0 <= 0xF4 {
            guard pos &+ 4 <= count else { return 0 }
            let b1 = base[pos &+ 1], b2 = base[pos &+ 2], b3 = base[pos &+ 3]
            guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return 0 }
            if b0 == 0xF0 && b1 < 0x90 { return 0 }
            if b0 == 0xF4 && b1 >= 0x90 { return 0 }
            return 4
        }
        return 0
    }

    /// Encodes a valid Unicode scalar value as UTF-8 bytes into `out`.
    func appendUTF8(scalar: UInt32, into out: inout [UInt8]) {
        if scalar < 0x80 {
            out.append(UInt8(scalar))
        } else if scalar < 0x800 {
            out.append(UInt8(0xC0 | (scalar >> 6)))
            out.append(UInt8(0x80 | (scalar & 0x3F)))
        } else if scalar < 0x10000 {
            out.append(UInt8(0xE0 | (scalar >> 12)))
            out.append(UInt8(0x80 | ((scalar >> 6) & 0x3F)))
            out.append(UInt8(0x80 | (scalar & 0x3F)))
        } else {
            out.append(UInt8(0xF0 | (scalar >> 18)))
            out.append(UInt8(0x80 | ((scalar >> 12) & 0x3F)))
            out.append(UInt8(0x80 | ((scalar >> 6) & 0x3F)))
            out.append(UInt8(0x80 | (scalar & 0x3F)))
        }
    }

    /// Strict 36-byte UUID check (`8-4-4-4-12` ASCII hex).
    func isUUID(utf8 bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard bytes.count == 36, let base = bytes.baseAddress else { return false }
        guard base[8] == 0x2D, base[13] == 0x2D, base[18] == 0x2D, base[23] == 0x2D else { return false }
        let table = Self.hexValueTable
        var i = 0
        while i < 36 {
            if i != 8 && i != 13 && i != 18 && i != 23 {
                let b = base[i]
                if b >= 128 || table[Int(b)] == 0xFF { return false }
            }
            i &+= 1
        }
        return true
    }

    func isUUID(_ value: String) -> Bool {
        guard value.utf8.count == 36 else { return false }
        if let fast = value.utf8.withContiguousStorageIfAvailable({ isUUID(utf8: $0) }) { return fast }
        var copy = value
        return copy.withUTF8 { isUUID(utf8: $0) }
    }

    /// Parses a 36-char ASCII UUID into two big-endian `UInt64`s (16 raw bytes) with zero allocations.
    func parseUUIDBytes(_ value: String) -> (UInt64, UInt64)? {
        guard value.utf8.count == 36 else { return nil }
        let table = Self.hexValueTable
        func parse(_ buf: UnsafeBufferPointer<UInt8>) -> (UInt64, UInt64)? {
            guard buf.count == 36, let base = buf.baseAddress else { return nil }
            guard base[8] == 0x2D, base[13] == 0x2D, base[18] == 0x2D, base[23] == 0x2D else { return nil }
            var hi: UInt64 = 0, lo: UInt64 = 0
            var nibbleIndex = 0, i = 0
            while i < 36 {
                if i == 8 || i == 13 || i == 18 || i == 23 { i &+= 1; continue }
                let b = base[i]
                if b >= 128 { return nil }
                let v = table[Int(b)]
                if v == 0xFF { return nil }
                if nibbleIndex < 16 { hi = (hi << 4) | UInt64(v) } else { lo = (lo << 4) | UInt64(v) }
                nibbleIndex &+= 1; i &+= 1
            }
            return (hi, lo)
        }
        if let fast = value.utf8.withContiguousStorageIfAvailable(parse) { return fast }
        var copy = value
        return copy.withUTF8(parse)
    }

    /// Formats 16 raw UUID bytes (`uuid_t`) into an uppercase 36-char ASCII UUID string.
    func formatUUIDBytes(_ raw: uuid_t) -> String {
        var copy = raw
        let hex = Self.hexUpperDigits
        return withUnsafeBytes(of: &copy) { bytes in
            String(unsafeUninitializedCapacity: 36) { out in
                var dst = 0
                for i in 0..<16 {
                    if i == 4 || i == 6 || i == 8 || i == 10 { out[dst] = 0x2D; dst &+= 1 }
                    let b = bytes[i]
                    out[dst] = hex[Int(b >> 4)]
                    out[dst &+ 1] = hex[Int(b & 0x0F)]
                    dst &+= 2
                }
                return 36
            }
        }
    }

    /// Returns `value` unchanged when no ASCII lowercase letter is present, else `value.uppercased()`.
    func uppercasedASCIIHexIfNeeded(_ value: String) -> String {
        value.utf8.contains { $0 >= 0x61 && $0 <= 0x7A } ? value.uppercased() : value
    }

    /// `^[A-Za-z0-9 ._+()\-]{1,64}$`
    func isValidImageName(utf8 bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = bytes.count
        guard count >= 1 && count <= 64, let base = bytes.baseAddress else { return false }
        let table = Self.safeCharTable
        var i = 0
        while i < count {
            let b = base[i]
            if b >= 128 || table[Int(b)] == 0 { return false }
            i &+= 1
        }
        return true
    }

    /// `^[a-z0-9_.\-]{1,48}$`
    func isValidSignpostName(_ name: String) -> Bool {
        let count = name.utf8.count
        guard count >= 1 && count <= 48 else { return false }
        let table = Self.signpostCharTable
        for b in name.utf8 where b >= 128 || table[Int(b)] == 0 { return false }
        return true
    }

    /// `^[0-9]{4}-[0-9]{2}-[0-9]{2}$`
    func isValidDay(_ day: String) -> Bool {
        guard day.utf8.count == 10 else { return false }
        func check(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
            guard buf.count == 10, let b = buf.baseAddress else { return false }
            return isASCIIDigit(b[0]) && isASCIIDigit(b[1]) && isASCIIDigit(b[2]) && isASCIIDigit(b[3])
                && b[4] == 0x2D && isASCIIDigit(b[5]) && isASCIIDigit(b[6])
                && b[7] == 0x2D && isASCIIDigit(b[8]) && isASCIIDigit(b[9])
        }
        if let fast = day.utf8.withContiguousStorageIfAvailable(check) { return fast }
        var copy = day
        return copy.withUTF8(check)
    }

    /// `^[0-9]{1,6}(\.[0-9]{1,6}){0,3}$`
    func isValidVersion(_ version: String) -> Bool {
        let count = version.utf8.count
        guard count >= 1 && count <= 27 else { return false }
        var parts = 1, digits = 0
        for b in version.utf8 {
            if isASCIIDigit(b) {
                digits &+= 1
                if digits > 6 { return false }
            } else if b == 0x2E {
                if digits == 0 || parts >= 4 { return false }
                parts &+= 1; digits = 0
            } else {
                return false
            }
        }
        return digits >= 1
    }

    /// `^[0-9]{1,20}$`
    func isValidBuildDigits(_ build: String) -> Bool {
        let count = build.utf8.count
        guard count >= 1 && count <= 20 else { return false }
        for b in build.utf8 where !isASCIIDigit(b) { return false }
        return true
    }

    /// Whether `path` starts with `/` and has no empty, `.`, or `..` components.
    func isPlainAbsolutePath(_ path: String) -> Bool {
        func check(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
            let count = buf.count
            guard count >= 2, let base = buf.baseAddress, base[0] == 0x2F else { return false }
            var segStart = 1, i = 1
            while i < count {
                if base[i] == 0x2F {
                    let len = i &- segStart
                    if len == 0 || (len == 1 && base[segStart] == 0x2E)
                        || (len == 2 && base[segStart] == 0x2E && base[segStart &+ 1] == 0x2E) { return false }
                    segStart = i &+ 1
                }
                i &+= 1
            }
            let len = count &- segStart
            return len > 0 && !(len == 1 && base[segStart] == 0x2E)
                && !(len == 2 && base[segStart] == 0x2E && base[segStart &+ 1] == 0x2E)
        }
        if let fast = path.utf8.withContiguousStorageIfAvailable(check) { return fast }
        var copy = path
        return copy.withUTF8(check)
    }

    /// Pure-ASCII run of 32+ letters & digits holding at least one letter and one digit.
    func hasTokenRun(asciiUTF8 bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = bytes.count
        guard count >= 32, let base = bytes.baseAddress else { return false }
        var length = 0, hasLetter = false, hasDigit = false, i = 0
        while i < count {
            let b = base[i]
            let lower = b | 0x20
            if lower >= 0x61 && lower <= 0x7A {
                length &+= 1; hasLetter = true
                if length >= 32 && hasDigit { return true }
            } else if b >= 0x30 && b <= 0x39 {
                length &+= 1; hasDigit = true
                if length >= 32 && hasLetter { return true }
            } else {
                length = 0; hasLetter = false; hasDigit = false
            }
            i &+= 1
        }
        return false
    }

    /// `^Apple M[0-9]{1,2}( (Pro|Max|Ultra))?$` on an already-trimmed string.
    func isAppleSiliconBrand(_ trimmed: String) -> Bool {
        let count = trimmed.utf8.count
        guard count >= 8 && count <= 15 else { return false }
        func check(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
            guard buf.count >= 8, let b = buf.baseAddress else { return false }
            guard b[0] == 0x41, b[1] == 0x70, b[2] == 0x70, b[3] == 0x6C, b[4] == 0x65, b[5] == 0x20, b[6] == 0x4D,
                  isASCIIDigit(b[7]) else { return false }
            var pos = 8
            if pos < buf.count && isASCIIDigit(b[pos]) { pos &+= 1 }
            let rem = buf.count &- pos
            if rem == 0 { return true }
            guard b[pos] == 0x20 else { return false }
            if rem == 4 {
                return (b[pos &+ 1] == 0x50 && b[pos &+ 2] == 0x72 && b[pos &+ 3] == 0x6F)
                    || (b[pos &+ 1] == 0x4D && b[pos &+ 2] == 0x61 && b[pos &+ 3] == 0x78)
            }
            if rem == 6 {
                return b[pos &+ 1] == 0x55 && b[pos &+ 2] == 0x6C && b[pos &+ 3] == 0x74
                    && b[pos &+ 4] == 0x72 && b[pos &+ 5] == 0x61
            }
            return false
        }
        if let fast = trimmed.utf8.withContiguousStorageIfAvailable(check) { return fast }
        var copy = trimmed
        return copy.withUTF8(check)
    }

    /// Case-insensitive `"intel"` check with zero-alloc ASCII fast path and localized fallback.
    func containsIntel(_ trimmed: String) -> Bool {
        let fast: Bool? = trimmed.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            let count = buf.count
            guard let base = buf.baseAddress else { return false }
            for i in 0..<count where base[i] >= 0x80 { return nil }
            guard count >= 5 else { return false }
            var i = 0
            let limit = count &- 5
            while i <= limit {
                if (base[i] | 0x20) == 0x69 && (base[i &+ 1] | 0x20) == 0x6E && (base[i &+ 2] | 0x20) == 0x74
                    && (base[i &+ 3] | 0x20) == 0x65 && (base[i &+ 4] | 0x20) == 0x6C { return true }
                i &+= 1
            }
            return false
        } ?? nil
        return fast ?? trimmed.localizedCaseInsensitiveContains("intel")
    }

    /// Trims leading/trailing whitespace (`CharacterSet.whitespaces`) with zero-alloc ASCII fast path.
    func trimWhitespaces(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        let fast: String? = raw.utf8.withContiguousStorageIfAvailable { buf -> String? in
            let count = buf.count
            guard let base = buf.baseAddress else { return "" }
            var start = 0
            while start < count {
                let b = base[start]
                if b == 0x20 || b == 0x09 { start &+= 1; continue }
                if b >= 0x80 { return nil }
                break
            }
            var end = count
            while end > start {
                let b = base[end &- 1]
                if b == 0x20 || b == 0x09 { end &-= 1; continue }
                if b >= 0x80 { return nil }
                break
            }
            if start == 0 && end == count { return raw }
            if start == end { return "" }
            return String(decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: end &- start), as: UTF8.self)
        } ?? nil
        return fast ?? raw.trimmingCharacters(in: .whitespaces)
    }
}
