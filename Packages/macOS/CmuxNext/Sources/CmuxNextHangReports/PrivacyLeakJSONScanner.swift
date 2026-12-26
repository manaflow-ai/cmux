import Foundation

/// Zero-DOM streaming UTF-8 JSON scanner for ``PrivacyLeakScanner``.
///
/// Validates full RFC 8259 JSON syntax (with fragments allowed, matching
/// `JSONSerialization.jsonObject(with:options:[.fragmentsAllowed])`) while scanning every
/// object key and string value in-place with zero `NSDictionary`/`NSArray`/`NSString`
/// allocations and lazy JSON path materialization (zero path strings allocated on clean reports).
nonisolated enum PrivacyLeakJSONScanner {
    private static let maxDepth = 512

    static func scan(_ json: Data, rawTermsProvider: @escaping () -> [String]) -> [PrivacyLeakScanner.Finding] {
        if json.isEmpty {
            return [PrivacyLeakScanner.Finding(path: "$", kind: .notJSON)]
        }
        return json.withUnsafeBytes { raw -> [PrivacyLeakScanner.Finding] in
            let buf = raw.bindMemory(to: UInt8.self)
            guard let base = buf.baseAddress else {
                return [PrivacyLeakScanner.Finding(path: "$", kind: .notJSON)]
            }
            var parser = Scanner(base: base, count: buf.count, rawTermsProvider: rawTermsProvider)
            guard parser.parseDocument() else {
                return [PrivacyLeakScanner.Finding(path: "$", kind: .notJSON)]
            }
            return parser.findings
        }
    }

    private enum PathSegment {
        case unsafeKey
        case rawKey(Int, Int)
        case escapedKey(String)
        case index(Int)
    }

    private enum StringSpan {
        case rawASCII(Int, Int)
        case scratch
    }

    private struct Scanner {
        let base: UnsafePointer<UInt8>
        let count: Int
        let rawTermsProvider: () -> [String]
        var cachedTerms: PreparedForbiddenTerms?
        var pos: Int = 0
        var depth: Int = 0
        var pathStack: [PathSegment] = []
        var scratch: [UInt8] = []
        var findings: [PrivacyLeakScanner.Finding] = []

        init(base: UnsafePointer<UInt8>, count: Int, rawTermsProvider: @escaping () -> [String]) {
            self.base = base
            self.count = count
            self.rawTermsProvider = rawTermsProvider
            self.pathStack.reserveCapacity(16)
        }

        private mutating func preparedTerms() -> PreparedForbiddenTerms {
            if let cachedTerms { return cachedTerms }
            let computed = PreparedForbiddenTerms(rawTerms: rawTermsProvider())
            cachedTerms = computed
            return computed
        }

        mutating func parseDocument() -> Bool {
            skipWhitespace()
            guard pos < count, parseValue() else { return false }
            skipWhitespace()
            return pos == count
        }

        @inline(__always)
        private mutating func skipWhitespace() {
            while pos < count {
                let b = base[pos]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { pos &+= 1 } else { break }
            }
        }

        private mutating func parseValue() -> Bool {
            guard pos < count else { return false }
            switch base[pos] {
            case 0x7B: return parseObject()
            case 0x5B: return parseArray()
            case 0x22:
                guard let span = scanString() else { return false }
                if let kind = inspect(span, personal: true) {
                    findings.append(PrivacyLeakScanner.Finding(path: materializePath(), kind: kind))
                }
                return true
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
                return parseNumber()
            default:
                return false
            }
        }

        private mutating func parseObject() -> Bool {
            depth &+= 1
            guard depth <= PrivacyLeakJSONScanner.maxDepth else { return false }
            defer { depth &-= 1 }
            pos &+= 1
            skipWhitespace()
            guard pos < count else { return false }
            if base[pos] == 0x7D { pos &+= 1; return true }
            while pos < count {
                guard base[pos] == 0x22, let keySpan = scanString() else { return false }
                let keyKind = inspect(keySpan, personal: false)
                if let keyKind {
                    findings.append(PrivacyLeakScanner.Finding(path: materializePath() + ".<key>", kind: keyKind))
                    pathStack.append(.unsafeKey)
                } else {
                    switch keySpan {
                    case .rawASCII(let start, let end): pathStack.append(.rawKey(start, end))
                    case .scratch: pathStack.append(.escapedKey(String(decoding: scratch, as: UTF8.self)))
                    }
                }
                skipWhitespace()
                guard pos < count, base[pos] == 0x3A else { pathStack.removeLast(); return false }
                pos &+= 1
                skipWhitespace()
                let ok = parseValue()
                pathStack.removeLast()
                guard ok else { return false }
                skipWhitespace()
                guard pos < count else { return false }
                let sep = base[pos]
                if sep == 0x2C { pos &+= 1; skipWhitespace(); continue }
                if sep == 0x7D { pos &+= 1; return true }
                return false
            }
            return false
        }

        private mutating func parseArray() -> Bool {
            depth &+= 1
            guard depth <= PrivacyLeakJSONScanner.maxDepth else { return false }
            defer { depth &-= 1 }
            pos &+= 1
            skipWhitespace()
            guard pos < count else { return false }
            if base[pos] == 0x5D { pos &+= 1; return true }
            var idx = 0
            while pos < count {
                pathStack.append(.index(idx))
                let ok = parseValue()
                pathStack.removeLast()
                guard ok else { return false }
                skipWhitespace()
                guard pos < count else { return false }
                let sep = base[pos]
                if sep == 0x2C { pos &+= 1; skipWhitespace(); idx &+= 1; continue }
                if sep == 0x5D { pos &+= 1; return true }
                return false
            }
            return false
        }

        private mutating func parseNumber() -> Bool {
            let start = pos
            if base[pos] == 0x2D {
                pos &+= 1
                guard pos < count else { return false }
            }
            let intStart = pos
            let first = base[pos]
            if first == 0x30 {
                pos &+= 1
            } else if first >= 0x31 && first <= 0x39 {
                pos &+= 1
                while pos < count && base[pos] >= 0x30 && base[pos] <= 0x39 { pos &+= 1 }
            } else {
                return false
            }
            let intDigits = pos &- intStart
            if pos < count && base[pos] == 0x2E {
                pos &+= 1
                let fracStart = pos
                while pos < count && base[pos] >= 0x30 && base[pos] <= 0x39 { pos &+= 1 }
                guard pos > fracStart else { return false }
            }
            var hasExp = false
            if pos < count && (base[pos] == 0x65 || base[pos] == 0x45) {
                hasExp = true
                pos &+= 1
                if pos < count && (base[pos] == 0x2B || base[pos] == 0x2D) { pos &+= 1 }
                let expStart = pos
                while pos < count && base[pos] >= 0x30 && base[pos] <= 0x39 { pos &+= 1 }
                guard pos > expStart else { return false }
            }
            if hasExp || intDigits > 308 {
                let slice = UnsafeBufferPointer(start: base.advanced(by: start), count: pos &- start)
                guard let d = Double(String(decoding: slice, as: UTF8.self)), d.isFinite else { return false }
            }
            return true
        }

        private mutating func scanString() -> StringSpan? {
            pos &+= 1
            let rawStart = pos
            while pos < count {
                let b = base[pos]
                if b == 0x22 {
                    let end = pos
                    pos &+= 1
                    return .rawASCII(rawStart, end)
                }
                if b == 0x5C || b < 0x20 || b >= 0x80 {
                    return scanStringSlow(rawStart: rawStart)
                }
                pos &+= 1
            }
            return nil
        }

        private mutating func scanStringSlow(rawStart: Int) -> StringSpan? {
            scratch.removeAll(keepingCapacity: true)
            let prefixLen = pos &- rawStart
            if prefixLen > 0 {
                scratch.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: rawStart), count: prefixLen))
            }
            while pos < count {
                let b = base[pos]
                if b == 0x22 { pos &+= 1; return .scratch }
                if b < 0x20 { return nil }
                if b == 0x5C {
                    guard parseEscape() else { return nil }
                    continue
                }
                if b < 0x80 {
                    scratch.append(b); pos &+= 1; continue
                }
                let len = HangReportFastScanners.validNonASCIIUTF8Length(base: base, pos: pos, count: count)
                guard len > 0 else { return nil }
                for k in 0..<len { scratch.append(base[pos &+ k]) }
                pos &+= len
            }
            return nil
        }

        private mutating func parseEscape() -> Bool {
            pos &+= 1
            guard pos < count else { return false }
            switch base[pos] {
            case 0x22: scratch.append(0x22); pos &+= 1; return true
            case 0x5C: scratch.append(0x5C); pos &+= 1; return true
            case 0x2F: scratch.append(0x2F); pos &+= 1; return true
            case 0x62: scratch.append(0x08); pos &+= 1; return true
            case 0x66: scratch.append(0x0C); pos &+= 1; return true
            case 0x6E: scratch.append(0x0A); pos &+= 1; return true
            case 0x72: scratch.append(0x0D); pos &+= 1; return true
            case 0x74: scratch.append(0x09); pos &+= 1; return true
            case 0x75:
                pos &+= 1
                guard let u1 = HangReportFastScanners.parseHex4(base: base, pos: pos, count: count) else { return false }
                pos &+= 4
                let scalar: UInt32
                if u1 >= 0xD800 && u1 <= 0xDBFF {
                    guard pos &+ 6 <= count, base[pos] == 0x5C, base[pos &+ 1] == 0x75 else { return false }
                    pos &+= 2
                    guard let u2 = HangReportFastScanners.parseHex4(base: base, pos: pos, count: count),
                          u2 >= 0xDC00 && u2 <= 0xDFFF else { return false }
                    pos &+= 4
                    scalar = 0x10000 &+ ((u1 &- 0xD800) << 10) &+ (u2 &- 0xDC00)
                } else if u1 >= 0xDC00 && u1 <= 0xDFFF {
                    return false
                } else {
                    scalar = u1
                }
                HangReportFastScanners.appendUTF8(scalar: scalar, into: &scratch)
                return true
            default:
                return false
            }
        }

        private mutating func inspect(_ span: StringSpan, personal: Bool) -> PrivacyLeakScanner.Kind? {
            switch span {
            case .rawASCII(let start, let end):
                let slice = UnsafeBufferPointer(start: base.advanced(by: start), count: end &- start)
                return inspectPurePrintableASCII(slice, personal: personal)
            case .scratch:
                var hasNonASCIIOrCR = false
                for b in scratch where b >= 0x80 || b == 0x0D { hasNonASCIIOrCR = true; break }
                if !hasNonASCIIOrCR {
                    let needsPersonal = personal
                    let preCheck: PrivacyLeakScanner.Kind? = scratch.withUnsafeBufferPointer { buf in
                        let len = buf.count
                        if len > PrivacyLeakScanner.maxStringLength { return .tooLong }
                        if let ptr = buf.baseAddress {
                            let table = HangReportFastScanners.safeCharTable
                            var i = 0
                            while i < len {
                                let b = ptr[i]
                                if b >= 128 || table[Int(b)] == 0 { return .unsafeCharacter }
                                i &+= 1
                            }
                        }
                        if len == 36 && HangReportFastScanners.isUUID(utf8: buf) { return nil }
                        if len >= 32 && HangReportFastScanners.hasTokenRun(asciiUTF8: buf) { return .token }
                        return nil
                    }
                    if let preCheck { return preCheck }
                    if needsPersonal {
                        let isUUID = scratch.count == 36 && scratch.withUnsafeBufferPointer { HangReportFastScanners.isUUID(utf8: $0) }
                        if !isUUID {
                            let terms = preparedTerms()
                            if scratch.withUnsafeBufferPointer({ terms.containsForbiddenTerm(asciiUTF8: $0) }) {
                                return .personalTerm
                            }
                        }
                    }
                    return nil
                }
                let decoded = String(decoding: scratch, as: UTF8.self)
                if decoded.count > PrivacyLeakScanner.maxStringLength { return .tooLong }
                return .unsafeCharacter
            }
        }

        private mutating func inspectPurePrintableASCII(_ slice: UnsafeBufferPointer<UInt8>, personal: Bool) -> PrivacyLeakScanner.Kind? {
            let len = slice.count
            if len > PrivacyLeakScanner.maxStringLength { return .tooLong }
            if let ptr = slice.baseAddress {
                let table = HangReportFastScanners.safeCharTable
                var i = 0
                while i < len {
                    let b = ptr[i]
                    if b >= 128 || table[Int(b)] == 0 { return .unsafeCharacter }
                    i &+= 1
                }
            }
            if len == 36 && HangReportFastScanners.isUUID(utf8: slice) { return nil }
            if len >= 32 && HangReportFastScanners.hasTokenRun(asciiUTF8: slice) { return .token }
            if personal && preparedTerms().containsForbiddenTerm(asciiUTF8: slice) { return .personalTerm }
            return nil
        }

        private func materializePath() -> String {
            var out = "$"
            for segment in pathStack {
                switch segment {
                case .unsafeKey:
                    out += ".<key>"
                case .rawKey(let start, let end):
                    out += "."
                    out += String(decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: end &- start), as: UTF8.self)
                case .escapedKey(let key):
                    out += "."
                    out += key
                case .index(let idx):
                    out += "[\(idx)]"
                }
            }
            return out
        }
    }
}
