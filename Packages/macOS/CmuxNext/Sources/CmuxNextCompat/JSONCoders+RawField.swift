public import Foundation

public nonisolated extension JSONCoders {
    /// Returns the raw UTF-8 JSON slice of a top-level container (`[...]` or `{...}`) field named `key`
    /// in a JSON object `data` without decoding and re-encoding it; returns `nil` when absent, scalar, or malformed.
    static func rawJSONContainerField(_ key: String, in data: Data) -> String? {
        data.withUnsafeBytes { rawBuf in
            let bytes = rawBuf.bindMemory(to: UInt8.self)
            let n = bytes.count
            var i = 0
            skipJSONWS(bytes, &i)
            guard i < n, bytes[i] == 0x7B else { return nil }
            i += 1
            skipJSONWS(bytes, &i)
            if i < n, bytes[i] == 0x7D { return nil }
            var found: Range<Int>?
            var closed = false
            while i < n {
                skipJSONWS(bytes, &i)
                guard let name = decodeJSONKey(bytes, &i) else { return nil }
                skipJSONWS(bytes, &i)
                guard i < n, bytes[i] == 0x3A else { return nil }
                i += 1
                skipJSONWS(bytes, &i)
                let valStart = i
                let isContainer = i < n && (bytes[i] == 0x5B || bytes[i] == 0x7B)
                guard skipJSONValue(bytes, &i, depth: 0) else { return nil }
                if name == key { found = isContainer ? (valStart..<i) : nil }
                skipJSONWS(bytes, &i)
                guard i < n else { return nil }
                if bytes[i] == 0x7D { i += 1; closed = true; break }
                guard bytes[i] == 0x2C else { return nil }
                i += 1
            }
            skipJSONWS(bytes, &i)
            guard closed, i == n, let range = found else { return nil }
            return String(decoding: bytes[range], as: UTF8.self)
        }
    }

    private static func skipJSONWS(_ bytes: UnsafeBufferPointer<UInt8>, _ i: inout Int) {
        let n = bytes.count
        while i < n {
            let b = bytes[i]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { i += 1 } else { break }
        }
    }

    private static func decodeJSONKey(_ bytes: UnsafeBufferPointer<UInt8>, _ i: inout Int) -> String? {
        let n = bytes.count
        guard i < n, bytes[i] == 0x22 else { return nil }
        let quoteStart = i
        i += 1
        var hasEscape = false
        while i < n {
            let b = bytes[i]
            if b == 0x22 {
                let end = i
                i += 1
                if !hasEscape { return String(decoding: bytes[(quoteStart + 1)..<end], as: UTF8.self) }
                return try? decode(String.self, from: Data(bytes[quoteStart...end]))
            }
            if b == 0x5C { hasEscape = true; i += 2; if i > n { return nil }; continue }
            if b < 0x20 { return nil }
            i += 1
        }
        return nil
    }

    private static func skipJSONValue(_ bytes: UnsafeBufferPointer<UInt8>, _ i: inout Int, depth: Int) -> Bool {
        guard depth < 64 else { return false }
        skipJSONWS(bytes, &i)
        let n = bytes.count
        guard i < n else { return false }
        switch bytes[i] {
        case 0x22:
            return decodeJSONKey(bytes, &i) != nil
        case 0x7B:
            i += 1; skipJSONWS(bytes, &i)
            if i < n, bytes[i] == 0x7D { i += 1; return true }
            while i < n {
                skipJSONWS(bytes, &i)
                guard decodeJSONKey(bytes, &i) != nil else { return false }
                skipJSONWS(bytes, &i)
                guard i < n, bytes[i] == 0x3A else { return false }
                i += 1
                guard skipJSONValue(bytes, &i, depth: depth + 1) else { return false }
                skipJSONWS(bytes, &i)
                guard i < n else { return false }
                if bytes[i] == 0x7D { i += 1; return true }
                guard bytes[i] == 0x2C else { return false }
                i += 1
            }
            return false
        case 0x5B:
            i += 1; skipJSONWS(bytes, &i)
            if i < n, bytes[i] == 0x5D { i += 1; return true }
            while i < n {
                guard skipJSONValue(bytes, &i, depth: depth + 1) else { return false }
                skipJSONWS(bytes, &i)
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
