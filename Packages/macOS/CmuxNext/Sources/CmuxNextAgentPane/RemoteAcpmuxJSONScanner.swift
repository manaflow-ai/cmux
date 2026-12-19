import Foundation

/// Low-level iterative UTF-8 JSON scanner used by ``RemoteAcpmuxJSON``.
nonisolated enum RemoteAcpmuxJSONScanner {
    enum ScanStatus {
        case ok
        case fallback
        case invalid
    }

    enum StringScan {
        case plain(Range<Int>)
        case escaped(Range<Int>)
        case invalid
    }

    static let agentMessageChunk = Array("agent_message_chunk".utf8)
    static let agentThoughtChunk = Array("agent_thought_chunk".utf8)
    static let keyKind = Array("kind".utf8)

    static func hasNonUTF8Header(_ base: UnsafePointer<UInt8>, count: Int) -> Bool {
        let first = base[0]
        if first == 0x00 || first == 0xFE || first == 0xFF { return true }
        if first == 0xEF && count >= 3 && base[1] == 0xBB && base[2] == 0xBF { return true }
        return false
    }

    @inline(__always)
    static func equals(_ base: UnsafePointer<UInt8>, _ range: Range<Int>, _ literal: [UInt8]) -> Bool {
        guard range.count == literal.count else { return false }
        for offset in 0..<literal.count where base[range.lowerBound &+ offset] != literal[offset] {
            return false
        }
        return true
    }

    struct Scanner {
        let base: UnsafePointer<UInt8>
        let count: Int
        var index = 0

        @inline(__always)
        mutating func skipSpace() {
            while index < count {
                let byte = base[index]
                if byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 {
                    index &+= 1
                } else {
                    break
                }
            }
        }

        /// Scans a single JSON object starting at `{`, invoking `onMember` for each top-level
        /// `(key, value)` pair. Leaves `index` immediately after the matching `}`.
        mutating func scanObjectTopLevel(_ onMember: (StringScan, inout Scanner) -> ScanStatus) -> ScanStatus {
            guard index < count, base[index] == 0x7B else { return .invalid }
            index &+= 1
            skipSpace()
            guard index < count else { return .invalid }
            if base[index] == 0x7D {
                index &+= 1
                return .ok
            }
            while index < count {
                guard base[index] == 0x22 else { return .invalid }
                let key = scanString()
                if case .invalid = key { return .invalid }
                skipSpace()
                guard index < count, base[index] == 0x3A else { return .invalid }
                index &+= 1
                skipSpace()
                guard index < count else { return .invalid }
                let status = onMember(key, &self)
                if status != .ok { return status }
                skipSpace()
                guard index < count else { return .invalid }
                let sep = base[index]
                if sep == 0x7D {
                    index &+= 1
                    return .ok
                }
                guard sep == 0x2C else { return .invalid }
                index &+= 1
                skipSpace()
                if index < count && base[index] == 0x7D { return .fallback }
            }
            return .invalid
        }

        /// Iteratively skips and validates one RFC 8259 UTF-8 JSON value starting at `index`.
        /// Uses a 64-bit inline bitstack (zero heap allocations up to nesting depth 64).
        mutating func skipValue() -> ScanStatus {
            guard index < count else { return .invalid }
            let lead = base[index]
            if lead != 0x7B && lead != 0x5B {
                return skipPrimitive()
            }
            // Bit i == 1 means depth i is an object `{...}`; 0 means array `[...]`.
            var objectBits: UInt64 = 0
            var depth = 0
            // 0 = expectValue, 1 = expectValueOrEnd, 2 = expectKey, 3 = expectKeyOrEnd, 4 = expectCommaOrEnd
            var expect: UInt8 = 0
            while index < count {
                switch expect {
                case 0, 1:
                    let byte = base[index]
                    if expect == 0 && byte == 0x5D { return .fallback }
                    if expect == 1 && byte == 0x5D {
                        index &+= 1
                        depth &-= 1
                        if depth == 0 { return .ok }
                        expect = 4
                    } else if byte == 0x7B {
                        if depth >= 64 { return .fallback }
                        objectBits |= (1 as UInt64) << depth
                        depth &+= 1
                        index &+= 1
                        expect = 3
                    } else if byte == 0x5B {
                        if depth >= 64 { return .fallback }
                        objectBits &= ~((1 as UInt64) << depth)
                        depth &+= 1
                        index &+= 1
                        expect = 1
                    } else {
                        let status = skipPrimitive()
                        if status != .ok { return status }
                        expect = 4
                    }
                case 2, 3:
                    let byte = base[index]
                    if expect == 2 && byte == 0x7D { return .fallback }
                    if expect == 3 && byte == 0x7D {
                        index &+= 1
                        depth &-= 1
                        if depth == 0 { return .ok }
                        expect = 4
                    } else {
                        guard byte == 0x22 else { return .invalid }
                        if case .invalid = scanString() { return .invalid }
                        skipSpace()
                        guard index < count, base[index] == 0x3A else { return .invalid }
                        index &+= 1
                        expect = 0
                    }
                default: // expectCommaOrEnd (4)
                    let byte = base[index]
                    let isObject = (objectBits & ((1 as UInt64) << (depth &- 1))) != 0
                    if byte == 0x2C {
                        index &+= 1
                        expect = isObject ? 2 : 0
                    } else if (byte == 0x7D && isObject) || (byte == 0x5D && !isObject) {
                        index &+= 1
                        depth &-= 1
                        if depth == 0 { return .ok }
                        expect = 4
                    } else {
                        return .invalid
                    }
                }
                skipSpace()
            }
            return .invalid
        }

        @inline(__always)
        private mutating func skipPrimitive() -> ScanStatus {
            switch base[index] {
            case 0x22:
                if case .invalid = scanString() { return .invalid }
                return .ok
            case 0x74: // true
                guard index &+ 4 <= count,
                      base[index &+ 1] == 0x72, base[index &+ 2] == 0x75, base[index &+ 3] == 0x65 else {
                    return .invalid
                }
                index &+= 4
                return .ok
            case 0x66: // false
                guard index &+ 5 <= count,
                      base[index &+ 1] == 0x61, base[index &+ 2] == 0x6C,
                      base[index &+ 3] == 0x73, base[index &+ 4] == 0x65 else {
                    return .invalid
                }
                index &+= 5
                return .ok
            case 0x6E: // null
                guard index &+ 4 <= count,
                      base[index &+ 1] == 0x75, base[index &+ 2] == 0x6C, base[index &+ 3] == 0x6C else {
                    return .invalid
                }
                index &+= 4
                return .ok
            case 0x2D, 0x30...0x39:
                return scanNumber()
            default:
                return .invalid
            }
        }

        mutating func scanString() -> StringScan {
            index &+= 1
            let start = index
            var hadEscape = false
            let rawBase = UnsafeRawPointer(base)
            while index < count {
                // 8-byte SWAR fast loop over plain ASCII string characters (0x20..0x7F excluding `"` and `\`).
                while index &+ 8 <= count {
                    let word = rawBase.loadUnaligned(fromByteOffset: index, as: UInt64.self)
                    if (word & 0x8080_8080_8080_8080) != 0 { break }
                    let low = (word &- 0x2020_2020_2020_2020) & 0x8080_8080_8080_8080
                    let qx = word ^ 0x2222_2222_2222_2222
                    let quote = (qx &- 0x0101_0101_0101_0101) & ~qx & 0x8080_8080_8080_8080
                    let bx = word ^ 0x5C5C_5C5C_5C5C_5C5C
                    let slash = (bx &- 0x0101_0101_0101_0101) & ~bx & 0x8080_8080_8080_8080
                    if (low | quote | slash) != 0 { break }
                    index &+= 8
                }
                if index >= count { break }
                let byte = base[index]
                if byte >= 0x20 && byte < 0x80 && byte != 0x22 && byte != 0x5C {
                    index &+= 1
                    continue
                }
                if byte == 0x22 {
                    let end = index
                    index &+= 1
                    return hadEscape ? .escaped(start..<end) : .plain(start..<end)
                }
                if byte < 0x20 { return .invalid }
                if byte == 0x5C {
                    hadEscape = true
                    guard index &+ 1 < count else { return .invalid }
                    switch base[index &+ 1] {
                    case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                        index &+= 2
                    case 0x75:
                        guard let scalar = hex4(at: index &+ 2) else { return .invalid }
                        index &+= 6
                        if (0xD800...0xDBFF).contains(scalar) {
                            guard index &+ 6 <= count, base[index] == 0x5C, base[index &+ 1] == 0x75,
                                  let low = hex4(at: index &+ 2), (0xDC00...0xDFFF).contains(low) else {
                                return .invalid
                            }
                            index &+= 6
                        } else if (0xDC00...0xDFFF).contains(scalar) {
                            return .invalid
                        }
                    default:
                        return .invalid
                    }
                    continue
                }
                guard let seqLen = utf8SequenceLength(at: index) else { return .invalid }
                index &+= seqLen
            }
            return .invalid
        }

        private func hex4(at pos: Int) -> UInt32? {
            guard pos &+ 4 <= count else { return nil }
            var value: UInt32 = 0
            for offset in 0..<4 {
                let byte = base[pos &+ offset]
                let digit: UInt32
                if byte >= 0x30 && byte <= 0x39 {
                    digit = UInt32(byte &- 0x30)
                } else if byte >= 0x61 && byte <= 0x66 {
                    digit = UInt32(byte &- 0x61 &+ 10)
                } else if byte >= 0x41 && byte <= 0x46 {
                    digit = UInt32(byte &- 0x41 &+ 10)
                } else {
                    return nil
                }
                value = (value << 4) | digit
            }
            return value
        }

        private func utf8SequenceLength(at pos: Int) -> Int? {
            let lead = base[pos]
            if lead >= 0xC2 && lead <= 0xDF {
                guard pos &+ 2 <= count, (0x80...0xBF).contains(base[pos &+ 1]) else { return nil }
                return 2
            }
            if lead >= 0xE0 && lead <= 0xEF {
                guard pos &+ 3 <= count, (0x80...0xBF).contains(base[pos &+ 2]) else { return nil }
                let second = base[pos &+ 1]
                if lead == 0xE0 { guard (0xA0...0xBF).contains(second) else { return nil } }
                else if lead == 0xED { guard (0x80...0x9F).contains(second) else { return nil } }
                else { guard (0x80...0xBF).contains(second) else { return nil } }
                return 3
            }
            if lead >= 0xF0 && lead <= 0xF4 {
                guard pos &+ 4 <= count,
                      (0x80...0xBF).contains(base[pos &+ 2]),
                      (0x80...0xBF).contains(base[pos &+ 3]) else { return nil }
                let second = base[pos &+ 1]
                if lead == 0xF0 { guard (0x90...0xBF).contains(second) else { return nil } }
                else if lead == 0xF4 { guard (0x80...0x8F).contains(second) else { return nil } }
                else { guard (0x80...0xBF).contains(second) else { return nil } }
                return 4
            }
            return nil
        }

        private mutating func scanNumber() -> ScanStatus {
            let start = index
            if base[index] == 0x2D {
                index &+= 1
                guard index < count else { return .invalid }
            }
            let firstDigit = base[index]
            if firstDigit == 0x30 {
                index &+= 1
            } else if firstDigit >= 0x31 && firstDigit <= 0x39 {
                index &+= 1
                while index < count && base[index] >= 0x30 && base[index] <= 0x39 { index &+= 1 }
            } else {
                return .invalid
            }
            if index < count && base[index] == 0x2E {
                index &+= 1
                let fracStart = index
                while index < count && base[index] >= 0x30 && base[index] <= 0x39 { index &+= 1 }
                guard index > fracStart else { return .invalid }
            }
            if index < count && (base[index] == 0x65 || base[index] == 0x45) {
                index &+= 1
                if index < count && (base[index] == 0x2B || base[index] == 0x2D) { index &+= 1 }
                let expStart = index
                while index < count && base[index] >= 0x30 && base[index] <= 0x39 { index &+= 1 }
                guard index > expStart else { return .invalid }
                if index - expStart > 2 { return .fallback }
            }
            if index - start > 300 { return .fallback }
            return .ok
        }
    }

    static func scanEventsForFirstToken(base: UnsafePointer<UInt8>, range: Range<Int>) -> Bool? {
        var scanner = Scanner(base: base, count: range.upperBound)
        scanner.index = range.lowerBound &+ 1
        scanner.skipSpace()
        if scanner.index < range.upperBound && base[scanner.index] == 0x5D { return false }
        while scanner.index < range.upperBound {
            if base[scanner.index] == 0x7B {
                var matched = false
                var seenKind = false
                let status = scanner.scanObjectTopLevel { key, valueScanner in
                    guard case .plain(let keyRange) = key else { return .fallback }
                    if equals(base, keyRange, keyKind) {
                        if seenKind { return .fallback }
                        seenKind = true
                        guard valueScanner.index < range.upperBound else { return .invalid }
                        if base[valueScanner.index] == 0x22 {
                            switch valueScanner.scanString() {
                            case .plain(let valueRange):
                                matched = equals(base, valueRange, agentMessageChunk)
                                    || equals(base, valueRange, agentThoughtChunk)
                                return .ok
                            case .escaped: return .fallback
                            case .invalid: return .invalid
                            }
                        }
                        matched = false
                    }
                    return valueScanner.skipValue()
                }
                if status == .fallback { return nil }
                if status == .invalid { return false }
                if matched { return true }
            } else {
                let status = scanner.skipValue()
                if status == .fallback { return nil }
                if status == .invalid { return false }
            }
            scanner.skipSpace()
            guard scanner.index < range.upperBound else { return false }
            let sep = base[scanner.index]
            if sep == 0x5D { return false }
            guard sep == 0x2C else { return false }
            scanner.index &+= 1
            scanner.skipSpace()
        }
        return false
    }
}
