import CmuxAgentCursor
import Foundation

/// Single-pass UTF-8 JSON scanner for ``AgentCursorInputBridge/splitTyping(_:)``: extracts and validates
/// the `typing` object and slices it out of the raw JSON bytes without Foundation bridging or re-encoding.
struct AgentCursorTypingScanner {
    private let data: Data

    init(_ data: Data) { self.data = data }

    func split() throws -> (data: Data, typing: AgentTyping?) {
        try data.withUnsafeBytes { rawBuf in
            let bytes = rawBuf.bindMemory(to: UInt8.self)
            let n = bytes.count
            var i = 0
            skipWS(bytes, &i)
            guard i < n, bytes[i] == 0x7B else { return (data, nil) }
            i += 1
            skipWS(bytes, &i)
            if i < n, bytes[i] == 0x7D { return (data, nil) }

            var keptRanges: [Range<Int>] = []
            var typingRange: Range<Int>?
            var kindValue: String?
            var closed = false

            while i < n {
                skipWS(bytes, &i)
                let memberStart = i
                guard let key = decodeString(bytes, &i) else { return (data, nil) }
                skipWS(bytes, &i)
                guard i < n, bytes[i] == 0x3A else { return (data, nil) }
                i += 1
                skipWS(bytes, &i)
                let valStart = i
                if key == "kind" {
                    var kindIndex = i
                    if let s = decodeString(bytes, &kindIndex) {
                        kindValue = s
                        i = kindIndex
                    } else {
                        guard skipValue(bytes, &i, depth: 0) else { return (data, nil) }
                        kindValue = nil
                    }
                    keptRanges.append(memberStart..<i)
                } else if key == "typing" {
                    guard skipValue(bytes, &i, depth: 0) else { return (data, nil) }
                    typingRange = valStart..<i
                } else {
                    guard skipValue(bytes, &i, depth: 0) else { return (data, nil) }
                    keptRanges.append(memberStart..<i)
                }
                skipWS(bytes, &i)
                guard i < n else { return (data, nil) }
                if bytes[i] == 0x7D { i += 1; closed = true; break }
                guard bytes[i] == 0x2C else { return (data, nil) }
                i += 1
            }
            skipWS(bytes, &i)
            guard closed, i == n else { return (data, nil) }
            guard let tRange = typingRange else { return (data, nil) }
            guard let typing = parseTyping(bytes, start: tRange.lowerBound, end: tRange.upperBound) else {
                throw AutomationInputEventError.invalidField("typing")
            }
            guard kindValue == AutomationInputEvent.Kind.type.rawValue
                    || kindValue == AutomationInputEvent.Kind.key.rawValue else {
                throw AutomationInputEventError.invalidField("typing")
            }

            var out = Data()
            out.reserveCapacity(n - (tRange.upperBound - tRange.lowerBound))
            out.append(0x7B)
            if let base = bytes.baseAddress {
                for (index, range) in keptRanges.enumerated() {
                    if index > 0 { out.append(0x2C) }
                    out.append(base.advanced(by: range.lowerBound), count: range.count)
                }
            }
            out.append(0x7D)
            return (out, typing)
        }
    }

    private func skipWS(_ bytes: UnsafeBufferPointer<UInt8>, _ i: inout Int) {
        let n = bytes.count
        while i < n {
            let b = bytes[i]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { i += 1 } else { break }
        }
    }

    private func hexVal(_ b: UInt8) -> UInt32? {
        switch b {
        case 0x30...0x39: return UInt32(b - 0x30)
        case 0x41...0x46: return UInt32(b - 0x41 + 10)
        case 0x61...0x66: return UInt32(b - 0x61 + 10)
        default: return nil
        }
    }

    private func parseHex4(_ bytes: UnsafeBufferPointer<UInt8>, _ p: Int, end: Int) -> UInt32? {
        guard p + 4 <= end,
              let a = hexVal(bytes[p]), let b = hexVal(bytes[p + 1]),
              let c = hexVal(bytes[p + 2]), let d = hexVal(bytes[p + 3]) else { return nil }
        return (a << 12) | (b << 8) | (c << 4) | d
    }

    private func decodeString(_ bytes: UnsafeBufferPointer<UInt8>, _ i: inout Int) -> String? {
        let n = bytes.count
        guard i < n, bytes[i] == 0x22 else { return nil }
        i += 1
        let start = i
        var hasEscape = false
        while i < n {
            let b = bytes[i]
            if b == 0x22 {
                let end = i
                i += 1
                if !hasEscape { return String(decoding: bytes[start..<end], as: UTF8.self) }
                return unescapeString(bytes, start: start, end: end)
            }
            if b == 0x5C { hasEscape = true; i += 2; if i > n { return nil }; continue }
            if b < 0x20 { return nil }
            i += 1
        }
        return nil
    }

    private func unescapeString(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> String? {
        var out: [UInt8] = []
        out.reserveCapacity(end - start)
        var p = start
        while p < end {
            let b = bytes[p]
            if b != 0x5C { out.append(b); p += 1; continue }
            p += 1
            guard p < end else { return nil }
            switch bytes[p] {
            case 0x22: out.append(0x22); p += 1
            case 0x5C: out.append(0x5C); p += 1
            case 0x2F: out.append(0x2F); p += 1
            case 0x62: out.append(0x08); p += 1
            case 0x66: out.append(0x0C); p += 1
            case 0x6E: out.append(0x0A); p += 1
            case 0x72: out.append(0x0D); p += 1
            case 0x74: out.append(0x09); p += 1
            case 0x75:
                p += 1
                guard let unit = parseHex4(bytes, p, end: end) else { return nil }
                p += 4
                let scalar: Unicode.Scalar
                if unit >= 0xD800 && unit <= 0xDBFF {
                    guard p + 6 <= end, bytes[p] == 0x5C, bytes[p + 1] == 0x75,
                          let low = parseHex4(bytes, p + 2, end: end), low >= 0xDC00 && low <= 0xDFFF,
                          let combined = Unicode.Scalar(0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00)) else { return nil }
                    p += 6
                    scalar = combined
                } else {
                    guard let s = Unicode.Scalar(unit) else { return nil }
                    scalar = s
                }
                out.append(contentsOf: String(scalar).utf8)
            default:
                return nil
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private func decodeBool(_ bytes: UnsafeBufferPointer<UInt8>, _ i: inout Int, end: Int) -> Bool? {
        if i + 4 <= end, bytes[i] == 0x74, bytes[i + 1] == 0x72, bytes[i + 2] == 0x75, bytes[i + 3] == 0x65 {
            i += 4; return true
        }
        if i + 5 <= end, bytes[i] == 0x66, bytes[i + 1] == 0x61, bytes[i + 2] == 0x6C, bytes[i + 3] == 0x73, bytes[i + 4] == 0x65 {
            i += 5; return false
        }
        return nil
    }

    private func parseTyping(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> AgentTyping? {
        var i = start
        skipWS(bytes, &i)
        guard i < end, bytes[i] == 0x7B else { return nil }
        i += 1
        skipWS(bytes, &i)
        var typing = AgentTyping()
        if i < end, bytes[i] == 0x7D {
            i += 1; skipWS(bytes, &i)
            return i == end ? typing : nil
        }
        var closed = false
        while i < end {
            skipWS(bytes, &i)
            guard let field = decodeString(bytes, &i) else { return nil }
            skipWS(bytes, &i)
            guard i < end, bytes[i] == 0x3A else { return nil }
            i += 1
            skipWS(bytes, &i)
            switch field {
            case "text":
                guard let text = decodeString(bytes, &i), text.count <= AgentTyping.maxTextLength else { return nil }
                typing.text = text
            case "key":
                guard let key = decodeString(bytes, &i), !key.isEmpty else { return nil }
                typing.key = key
            case "modifiers":
                guard i < end, bytes[i] == 0x5B else { return nil }
                i += 1; skipWS(bytes, &i)
                var modifiers: [String] = []
                if i < end, bytes[i] == 0x5D {
                    i += 1
                } else {
                    var modsClosed = false
                    while i < end {
                        skipWS(bytes, &i)
                        guard let name = decodeString(bytes, &i),
                              name == "Alt" || name == "Control" || name == "Meta" || name == "Shift" else { return nil }
                        modifiers.append(name)
                        skipWS(bytes, &i)
                        guard i < end else { return nil }
                        if bytes[i] == 0x5D { i += 1; modsClosed = true; break }
                        guard bytes[i] == 0x2C else { return nil }
                        i += 1
                    }
                    guard modsClosed else { return nil }
                }
                typing.modifiers = modifiers
            case "masked":
                guard let flag = decodeBool(bytes, &i, end: end) else { return nil }
                typing.masked = flag
            case "replace":
                guard let flag = decodeBool(bytes, &i, end: end) else { return nil }
                typing.replace = flag
            default:
                return nil
            }
            skipWS(bytes, &i)
            guard i < end else { return nil }
            if bytes[i] == 0x7D { i += 1; closed = true; break }
            guard bytes[i] == 0x2C else { return nil }
            i += 1
        }
        skipWS(bytes, &i)
        return closed && i == end ? typing : nil
    }

    private func skipValue(_ bytes: UnsafeBufferPointer<UInt8>, _ i: inout Int, depth: Int) -> Bool {
        guard depth < 64 else { return false }
        skipWS(bytes, &i)
        let n = bytes.count
        guard i < n else { return false }
        switch bytes[i] {
        case 0x22:
            return decodeString(bytes, &i) != nil
        case 0x7B:
            i += 1; skipWS(bytes, &i)
            if i < n, bytes[i] == 0x7D { i += 1; return true }
            while i < n {
                skipWS(bytes, &i)
                guard decodeString(bytes, &i) != nil else { return false }
                skipWS(bytes, &i)
                guard i < n, bytes[i] == 0x3A else { return false }
                i += 1
                guard skipValue(bytes, &i, depth: depth + 1) else { return false }
                skipWS(bytes, &i)
                guard i < n else { return false }
                if bytes[i] == 0x7D { i += 1; return true }
                guard bytes[i] == 0x2C else { return false }
                i += 1
            }
            return false
        case 0x5B:
            i += 1; skipWS(bytes, &i)
            if i < n, bytes[i] == 0x5D { i += 1; return true }
            while i < n {
                guard skipValue(bytes, &i, depth: depth + 1) else { return false }
                skipWS(bytes, &i)
                guard i < n else { return false }
                if bytes[i] == 0x5D { i += 1; return true }
                guard bytes[i] == 0x2C else { return false }
                i += 1
            }
            return false
        case 0x74:
            guard i + 4 <= n, bytes[i + 1] == 0x72, bytes[i + 2] == 0x75, bytes[i + 3] == 0x65 else { return false }
            i += 4; return true
        case 0x66:
            guard i + 5 <= n, bytes[i + 1] == 0x61, bytes[i + 2] == 0x6C, bytes[i + 3] == 0x73, bytes[i + 4] == 0x65 else { return false }
            i += 5; return true
        case 0x6E:
            guard i + 4 <= n, bytes[i + 1] == 0x75, bytes[i + 2] == 0x6C, bytes[i + 3] == 0x6C else { return false }
            i += 4; return true
        default:
            let start = i
            if bytes[i] == 0x2D { i += 1 }
            guard i < n else { return false }
            if bytes[i] == 0x30 { i += 1 } else if bytes[i] >= 0x31 && bytes[i] <= 0x39 {
                while i < n && bytes[i] >= 0x30 && bytes[i] <= 0x39 { i += 1 }
            } else { return false }
            if i < n, bytes[i] == 0x2E {
                i += 1; let frac = i
                while i < n && bytes[i] >= 0x30 && bytes[i] <= 0x39 { i += 1 }
                guard i > frac else { return false }
            }
            if i < n, bytes[i] == 0x65 || bytes[i] == 0x45 {
                i += 1
                if i < n, bytes[i] == 0x2B || bytes[i] == 0x2D { i += 1 }
                let exp = i
                while i < n && bytes[i] >= 0x30 && bytes[i] <= 0x39 { i += 1 }
                guard i > exp else { return false }
            }
            return i > start
        }
    }
}
