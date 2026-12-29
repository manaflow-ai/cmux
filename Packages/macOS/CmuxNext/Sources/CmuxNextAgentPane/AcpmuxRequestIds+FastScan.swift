import Foundation

nonisolated extension AcpmuxRequestIds {
    @inline(__always) private static func isJSONWS(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D }
    @inline(__always) private static func isJSONIDEnd(_ b: UInt8) -> Bool { b == 0x2C || b == 0x7D || isJSONWS(b) }

    /// `text` with the bytes at `span` (the relay id) replaced by `pageID` (a JSON value's text).
    static func splice(_ text: String, _ span: Range<Int>, _ pageID: String) -> String {
        var text = text
        var pageID = pageID
        return text.withUTF8 { bytes in
            pageID.withUTF8 { idBytes in
                let total = span.lowerBound + idBytes.count + (bytes.count - span.upperBound)
                if let src = bytes.baseAddress,
                   span.lowerBound >= 0, span.lowerBound <= span.upperBound, span.upperBound <= bytes.count,
                   (span.lowerBound == bytes.count || (src[span.lowerBound] & 0xC0) != 0x80),
                   (span.upperBound == bytes.count || (src[span.upperBound] & 0xC0) != 0x80) {
                    return String(unsafeUninitializedCapacity: total) { dst in
                        guard let out = dst.baseAddress else { return 0 }
                        if span.lowerBound > 0 { out.initialize(from: src, count: span.lowerBound) }
                        if idBytes.count > 0, let idSrc = idBytes.baseAddress {
                            (out + span.lowerBound).initialize(from: idSrc, count: idBytes.count)
                        }
                        let tail = bytes.count - span.upperBound
                        if tail > 0 { (out + span.lowerBound + idBytes.count).initialize(from: src + span.upperBound, count: tail) }
                        return total
                    }
                }
                var out = [UInt8](); out.reserveCapacity(total)
                out.append(contentsOf: bytes[..<span.lowerBound]); out.append(contentsOf: idBytes); out.append(contentsOf: bytes[span.upperBound...])
                return String(decoding: out, as: UTF8.self)
            }
        }
    }

    /// A raw JSON id back to its value.
    static func value(_ raw: String) -> Any? {
        var raw = raw
        let fast: Any?? = raw.withUTF8 { bytes -> Any?? in
            guard let base = bytes.baseAddress, !bytes.isEmpty else { return nil }
            var start = 0, end = bytes.count
            while start < end && isJSONWS(base[start]) { start += 1 }
            while end > start && isJSONWS(base[end - 1]) { end -= 1 }
            let len = end - start
            guard len > 0 else { return nil }
            let first = base[start]
            if first == 0x30 && len == 1 { return NSNumber(value: 0) }
            if first >= 0x31 && first <= 0x39 && len <= 18 {
                var n = Int(first - 0x30), ok = true
                for k in (start + 1)..<end { let b = base[k]; if b < 0x30 || b > 0x39 { ok = false; break }; n = n * 10 + Int(b - 0x30) }
                if ok { return NSNumber(value: n) }
            }
            if first == 0x22 && len >= 2 && base[end - 1] == 0x22 {
                var plain = true
                for k in (start + 1)..<(end - 1) { let b = base[k]; if b == 0x22 || b == 0x5C || b < 0x20 { plain = false; break } }
                if plain { return String(decoding: UnsafeBufferPointer(start: base + start + 1, count: len - 2), as: UTF8.self) }
            }
            return nil
        }
        if let fast { return fast }
        return try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: [.fragmentsAllowed])
    }

    static func encode(_ object: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Finds the top-level `method` key and value without constructing a JSON object. The duplicate-key
    /// validator has already established that this is well-formed JSON, so this small scanner only
    /// needs to track strings and nesting; it avoids mistaking a transcript field named `method`
    /// for the frame's method when deciding whether a reply needs a full parse.
    struct MethodScan {
        var found: Bool
        var value: String?
        var valueEscaped = false
        /// The byte range of a top-level `"id"` whose value is a plain non-negative integer; nil
        /// when there is none, or when any top-level key holds an escape (the parse decides then).
        var id: Range<Int>?
        /// Whether a top-level `result` or `error` key was seen (read only when no method was found).
        var result = false
        var error = false
        /// Whether a top-level key holds an escape (read only when no method was found).
        var escapedKey = false
    }

    static func topLevelMethod(_ text: String) -> MethodScan {
        var text = text
        return text.withUTF8 { bytes in
            let count = bytes.count
            guard let base = bytes.baseAddress, count > 0 else { return MethodScan(found: false, value: nil) }
            let raw = UnsafeRawPointer(base)
            var depth = 0
            var i = 0
            var reply = MethodScan(found: false, value: nil)
            while i < count {
                let b = base[i]
                if b == 0x22 { // string
                    let start = i + 1
                    i = start
                    var sawEscape = false
                    while i < count {
                        #if _endian(little)
                        while i + 8 <= count {
                            let word = raw.loadUnaligned(fromByteOffset: i, as: UInt64.self)
                            let q = word ^ 0x2222_2222_2222_2222
                            let s = word ^ 0x5C5C_5C5C_5C5C_5C5C
                            let hits = (((q &- 0x0101_0101_0101_0101) & ~q) | ((s &- 0x0101_0101_0101_0101) & ~s)) & 0x8080_8080_8080_8080
                            if hits != 0 { i += hits.trailingZeroBitCount >> 3; break }
                            i += 8
                        }
                        if i >= count { break }
                        #endif
                        let byte = base[i]
                        if byte == 0x22 { break }
                        if byte == 0x5C { sawEscape = true; i += 2; continue }
                        i += 1
                    }
                    if depth == 1, i < count {
                        var next = i + 1
                        while next < count && isJSONWS(base[next]) { next += 1 }
                        if next < count, base[next] == 0x3A {
                            if sawEscape { reply.escapedKey = true }
                            let keyLen = i - start
                            if keyLen == 6 {
                                if base[start] == 0x6D, base[start + 1] == 0x65, base[start + 2] == 0x74,
                                   base[start + 3] == 0x68, base[start + 4] == 0x6F, base[start + 5] == 0x64 {
                                    var v = next + 1
                                    while v < count && isJSONWS(base[v]) { v += 1 }
                                    guard v < count, base[v] == 0x22 else { return MethodScan(found: true, value: nil) }
                                    let vStart = v + 1; v = vStart; var sawValEsc = false
                                    while v < count {
                                        let vb = base[v]; if vb == 0x22 { break }
                                        if vb == 0x5C { sawValEsc = true; v += 2; continue }; v += 1
                                    }
                                    if v >= count { return MethodScan(found: true, value: nil) }
                                    return MethodScan(found: true, value: String(decoding: UnsafeBufferPointer(start: base + vStart, count: v - vStart), as: UTF8.self), valueEscaped: sawValEsc)
                                } else if base[start] == 0x72, base[start + 1] == 0x65, base[start + 2] == 0x73,
                                          base[start + 3] == 0x75, base[start + 4] == 0x6C, base[start + 5] == 0x74 {
                                    reply.result = true
                                }
                            } else if keyLen == 5 {
                                if base[start] == 0x65, base[start + 1] == 0x72, base[start + 2] == 0x72,
                                   base[start + 3] == 0x6F, base[start + 4] == 0x72 {
                                    reply.error = true
                                }
                            } else if keyLen == 2, base[start] == 0x69, base[start + 1] == 0x64 {
                                var value = next + 1
                                while value < count && isJSONWS(base[value]) { value += 1 }
                                var end = value
                                while end < count, base[end] >= 0x30 && base[end] <= 0x39 { end += 1 }
                                // A plain integer: digits, then a separator (no fraction, exponent or sign).
                                let plain = end > value && (end == count || isJSONIDEnd(base[end]))
                                reply.id = plain ? value..<end : nil
                            }
                        }
                    }
                    i += 1
                } else if b == 0x7B || b == 0x5B { depth += 1; i += 1
                } else if b == 0x7D || b == 0x5D { depth -= 1; i += 1
                } else { i += 1 }
            }
            if reply.escapedKey { reply.id = nil }
            return reply
        }
    }
}
