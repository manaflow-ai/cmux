import Darwin
import Foundation

/// Single-pass UTF-8 byte scanner for routing top-level daemon push events and `cmux.protocol/2`
/// stream lines (`stream_item` / `stream_end`) without allocating a Foundation `JSONDecoder` tree.
///
/// Returns `nil` for RPC responses (`ok`/`id`/`error`), `refused` frames, duplicate routing keys,
/// escaped routing strings, deeply nested payloads (>64), or malformed JSON so callers fall back
/// cleanly to `JSONDecoder.decode(LineTransport.Envelope.self, from:)`.
struct LineTransportRouteScanner {
    enum Route: Equatable, Sendable {
        case event(String)
        case stream(streamID: String?)
    }

    private struct Bytes {
        let base: UnsafePointer<UInt8>
        let count: Int

        @inline(__always)
        func at(_ index: Int) -> UInt8 {
            index >= 0 && index < count ? base.advanced(by: index).pointee : 0
        }

        func equals(_ range: Range<Int>, _ name: StaticString) -> Bool {
            guard range.count == name.utf8CodeUnitCount, range.lowerBound >= 0, range.upperBound <= count else { return false }
            return memcmp(base.advanced(by: range.lowerBound), name.utf8Start, range.count) == 0
        }

        func string(_ range: Range<Int>) -> String {
            String(decoding: UnsafeBufferPointer(start: base.advanced(by: range.lowerBound), count: range.count), as: UTF8.self)
        }
    }

    private static let quote = UInt8(ascii: "\"")
    private static let backslash = UInt8(ascii: "\\")
    private static let openBrace = UInt8(ascii: "{")
    private static let closeBrace = UInt8(ascii: "}")
    private static let openBracket = UInt8(ascii: "[")
    private static let closeBracket = UInt8(ascii: "]")
    private static let comma = UInt8(ascii: ",")
    private static let colon = UInt8(ascii: ":")

    static func scan(_ line: Data) -> Route? {
        line.withUnsafeBytes { raw -> Route? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count >= 2 else { return nil }
            return scan(Bytes(base: base, count: raw.count))
        }
    }

    private static func scan(_ b: Bytes) -> Route? {
        var i = 0
        let n = b.count

        func skipSpace() {
            while i < n {
                let c = b.at(i)
                guard c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 else { return }
                i += 1
            }
        }

        func scanPlainString() -> Range<Int>? {
            guard b.at(i) == quote else { return nil }
            let start = i + 1
            var j = start
            while j < n {
                let c = b.at(j)
                if c == quote {
                    i = j + 1
                    return start..<j
                }
                if c == backslash || c < 0x20 || c >= 0x80 { return nil }
                j += 1
            }
            return nil
        }

        func isContinuation(_ byte: UInt8) -> Bool {
            byte >= 0x80 && byte <= 0xBF
        }

        func skipUTF8Sequence(_ lead: UInt8) -> Bool {
            if lead >= 0xC2 && lead <= 0xDF {
                guard i + 2 <= n, isContinuation(b.at(i + 1)) else { return false }
                i += 2
                return true
            }
            if lead >= 0xE0 && lead <= 0xEF {
                guard i + 3 <= n else { return false }
                let b1 = b.at(i + 1)
                let b2 = b.at(i + 2)
                guard isContinuation(b2) else { return false }
                if lead == 0xE0 {
                    guard b1 >= 0xA0 && b1 <= 0xBF else { return false }
                } else if lead == 0xED {
                    guard b1 >= 0x80 && b1 <= 0x9F else { return false }
                } else {
                    guard isContinuation(b1) else { return false }
                }
                i += 3
                return true
            }
            if lead >= 0xF0 && lead <= 0xF4 {
                guard i + 4 <= n else { return false }
                let b1 = b.at(i + 1)
                let b2 = b.at(i + 2)
                let b3 = b.at(i + 3)
                guard isContinuation(b2), isContinuation(b3) else { return false }
                if lead == 0xF0 {
                    guard b1 >= 0x90 && b1 <= 0xBF else { return false }
                } else if lead == 0xF4 {
                    guard b1 >= 0x80 && b1 <= 0x8F else { return false }
                } else {
                    guard isContinuation(b1) else { return false }
                }
                i += 4
                return true
            }
            return false
        }

        func skipAnyString() -> Bool {
            guard b.at(i) == quote else { return false }
            i += 1
            while i < n {
                let c = b.at(i)
                if c == quote {
                    i += 1
                    return true
                }
                if c == backslash {
                    guard i + 2 <= n else { return false }
                    let esc = b.at(i + 1)
                    // RFC 8259 simple escapes only; `\uXXXX` (including surrogate pairs) falls back to JSONDecoder.
                    guard esc == quote || esc == backslash || esc == UInt8(ascii: "/")
                            || esc == UInt8(ascii: "b") || esc == UInt8(ascii: "f")
                            || esc == UInt8(ascii: "n") || esc == UInt8(ascii: "r")
                            || esc == UInt8(ascii: "t") else { return false }
                    i += 2
                    continue
                }
                if c < 0x20 { return false }
                if c >= 0x80 {
                    guard skipUTF8Sequence(c) else { return false }
                    continue
                }
                i += 1
            }
            return false
        }

        func consumeLiteral(_ literal: StaticString) -> Bool {
            let len = literal.utf8CodeUnitCount
            guard i + len <= n, memcmp(b.base.advanced(by: i), literal.utf8Start, len) == 0 else { return false }
            i += len
            return true
        }

        func skipNumber() -> Bool {
            let start = i
            if b.at(i) == UInt8(ascii: "-") { i += 1 }
            let digitsStart = i
            if b.at(i) == 48 {
                i += 1
                let next = b.at(i)
                if next >= 48 && next <= 57 { return false }
            } else {
                while i < n {
                    let c = b.at(i)
                    guard c >= 48 && c <= 57 else { break }
                    i += 1
                }
            }
            guard i > digitsStart else { return false }
            if b.at(i) == UInt8(ascii: ".") {
                i += 1
                let fracStart = i
                while i < n {
                    let c = b.at(i)
                    guard c >= 48 && c <= 57 else { break }
                    i += 1
                }
                guard i > fracStart else { return false }
            }
            let exp = b.at(i)
            if exp == UInt8(ascii: "e") || exp == UInt8(ascii: "E") {
                i += 1
                let sign = b.at(i)
                if sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-") { i += 1 }
                let expStart = i
                while i < n {
                    let c = b.at(i)
                    guard c >= 48 && c <= 57 else { break }
                    i += 1
                }
                guard i > expStart else { return false }
            }
            return i > start
        }

        func skipValue(depth: Int) -> Bool {
            guard depth <= 64 else { return false }
            skipSpace()
            let c = b.at(i)
            if c == quote { return skipAnyString() }
            if c == openBrace {
                i += 1
                skipSpace()
                if b.at(i) == closeBrace {
                    i += 1
                    return true
                }
                while i < n {
                    skipSpace()
                    guard skipAnyString() else { return false }
                    skipSpace()
                    guard b.at(i) == colon else { return false }
                    i += 1
                    guard skipValue(depth: depth + 1) else { return false }
                    skipSpace()
                    let sep = b.at(i)
                    if sep == comma {
                        i += 1
                        continue
                    }
                    if sep == closeBrace {
                        i += 1
                        return true
                    }
                    return false
                }
                return false
            }
            if c == openBracket {
                i += 1
                skipSpace()
                if b.at(i) == closeBracket {
                    i += 1
                    return true
                }
                while i < n {
                    guard skipValue(depth: depth + 1) else { return false }
                    skipSpace()
                    let sep = b.at(i)
                    if sep == comma {
                        i += 1
                        continue
                    }
                    if sep == closeBracket {
                        i += 1
                        return true
                    }
                    return false
                }
                return false
            }
            if c == UInt8(ascii: "t") { return consumeLiteral("true") }
            if c == UInt8(ascii: "f") { return consumeLiteral("false") }
            if c == UInt8(ascii: "n") { return consumeLiteral("null") }
            return skipNumber()
        }

        skipSpace()
        guard b.at(i) == openBrace else { return nil }
        i += 1
        skipSpace()
        if b.at(i) == closeBrace { return nil }

        var sawEvent = false
        var eventRange: Range<Int>?
        var sawType = false
        var typeRange: Range<Int>?
        var sawStreamID = false
        var streamIDRange: Range<Int>?

        while i < n {
            skipSpace()
            guard let key = scanPlainString() else { return nil }
            skipSpace()
            guard b.at(i) == colon else { return nil }
            i += 1
            skipSpace()

            if b.equals(key, "event") {
                if sawEvent { return nil }
                sawEvent = true
                if b.at(i) == UInt8(ascii: "n") {
                    guard consumeLiteral("null") else { return nil }
                } else {
                    guard let value = scanPlainString() else { return nil }
                    eventRange = value
                }
            } else if b.equals(key, "type") {
                if sawType { return nil }
                sawType = true
                if b.at(i) == UInt8(ascii: "n") {
                    guard consumeLiteral("null") else { return nil }
                } else {
                    guard let value = scanPlainString() else { return nil }
                    typeRange = value
                }
            } else if b.equals(key, "stream_id") {
                if sawStreamID { return nil }
                sawStreamID = true
                if b.at(i) == UInt8(ascii: "n") {
                    guard consumeLiteral("null") else { return nil }
                } else {
                    guard let value = scanPlainString() else { return nil }
                    streamIDRange = value
                }
            } else if b.equals(key, "ok") || b.equals(key, "id") || b.equals(key, "error")
                        || b.equals(key, "error_code") || b.equals(key, "error_details")
                        || b.equals(key, "reason") || b.equals(key, "retryable") {
                return nil
            } else {
                guard skipValue(depth: 1) else { return nil }
            }

            skipSpace()
            let sep = b.at(i)
            if sep == comma {
                i += 1
                continue
            }
            if sep == closeBrace {
                i += 1
                break
            }
            return nil
        }

        skipSpace()
        guard i == n else { return nil }

        if let typeRange {
            if b.equals(typeRange, "stream_item") || b.equals(typeRange, "stream_end") {
                return .stream(streamID: streamIDRange.map(b.string))
            }
            return nil
        }
        if let eventRange {
            return .event(b.string(eventRange))
        }
        return nil
    }
}
