import CmuxNextCompat
import Foundation

/// Zero-allocation UTF-8 encoder and single-pass decoder for `loopback-*` wire frames.
///
/// Replaces `JSONSerialization.data(withJSONObject:options:[.sortedKeys])` in `LoopbackForwardLine`
/// with direct sorted-key UTF-8 assembly (byte-for-byte identical, including `\/` escaping in base64)
/// and replaces `JSONDecoder` + `String` base64 copying in `LoopbackForwardEvent.decode`.
nonisolated struct LoopbackForwardWireScanner {
    init() {}

    private static let base64Alphabet: [UInt8] = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
    private static let invalidSextet: UInt8 = 0xFF
    private static let sextetTable: [UInt8] = (0..<256).map { value -> UInt8 in
        switch value {
        case 65...90: UInt8(truncatingIfNeeded: value - 65)
        case 97...122: UInt8(truncatingIfNeeded: value - 71)
        case 48...57: UInt8(truncatingIfNeeded: value + 4)
        case 43: 62
        case 47: 63
        default: invalidSextet
        }
    }

    private static let dataPrefix = Array(#"{"cmd":"loopback-data","data":""#.utf8)
    private static let dataStreamSep = Array(#"","stream":"#.utf8)
    private static let creditPrefix = Array(#"{"bytes":"#.utf8)
    private static let creditMid = Array(#","cmd":"loopback-credit","stream":"#.utf8)
    private static let shutdownPrefix = Array(#"{"cmd":"loopback-shutdown","stream":"#.utf8)
    private static let closePrefix = Array(#"{"cmd":"loopback-close","stream":"#.utf8)

    static func encodeData(stream: UInt64, bytes: Data) -> Data {
        let b64Len = ((bytes.count + 2) / 3) * 4
        var out: [UInt8] = []
        out.reserveCapacity(dataPrefix.count + b64Len + (b64Len >> 4) + dataStreamSep.count + 21)
        out.append(contentsOf: dataPrefix)
        appendBase64JSONEscaped(bytes, to: &out)
        out.append(contentsOf: dataStreamSep)
        appendUInt64(stream, to: &out)
        out.append(UInt8(ascii: "}"))
        return Data(out)
    }

    static func encodeCredit(stream: UInt64, bytes: Int) -> Data {
        var out: [UInt8] = []
        out.reserveCapacity(creditPrefix.count + creditMid.count + 42)
        out.append(contentsOf: creditPrefix)
        appendInt(bytes, to: &out)
        out.append(contentsOf: creditMid)
        appendUInt64(stream, to: &out)
        out.append(UInt8(ascii: "}"))
        return Data(out)
    }

    static func encodeShutdown(stream: UInt64) -> Data {
        var out: [UInt8] = []
        out.reserveCapacity(shutdownPrefix.count + 21)
        out.append(contentsOf: shutdownPrefix)
        appendUInt64(stream, to: &out)
        out.append(UInt8(ascii: "}"))
        return Data(out)
    }

    static func encodeClose(stream: UInt64) -> Data {
        var out: [UInt8] = []
        out.reserveCapacity(closePrefix.count + 21)
        out.append(contentsOf: closePrefix)
        appendUInt64(stream, to: &out)
        out.append(UInt8(ascii: "}"))
        return Data(out)
    }

    private static func appendBase64JSONEscaped(_ bytes: Data, to out: inout [UInt8]) {
        guard !bytes.isEmpty else { return }
        let slash = UInt8(ascii: "/")
        let backslash = UInt8(ascii: "\\")
        let equals = UInt8(ascii: "=")
        @inline(__always)
        func emit(_ ch: UInt8) {
            if ch == slash { out.append(backslash) }
            out.append(ch)
        }
        bytes.withUnsafeBytes { raw in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = raw.count
            base64Alphabet.withUnsafeBufferPointer { alphaBuf in
                guard let alpha = alphaBuf.baseAddress else { return }
                @inline(__always)
                func sym(_ idx: UInt32) -> UInt8 { alpha.advanced(by: Int(truncatingIfNeeded: idx)).pointee }
                var i = 0
                let fullEnd = count - (count % 3)
                while i < fullEnd {
                    let b0 = UInt32(truncatingIfNeeded: src.advanced(by: i).pointee)
                    let b1 = UInt32(truncatingIfNeeded: src.advanced(by: i + 1).pointee)
                    let b2 = UInt32(truncatingIfNeeded: src.advanced(by: i + 2).pointee)
                    let triple = (b0 << 16) | (b1 << 8) | b2
                    emit(sym((triple >> 18) & 0x3F))
                    emit(sym((triple >> 12) & 0x3F))
                    emit(sym((triple >> 6) & 0x3F))
                    emit(sym(triple & 0x3F))
                    i += 3
                }
                let rem = count - fullEnd
                if rem == 1 {
                    let b0 = UInt32(truncatingIfNeeded: src.advanced(by: i).pointee)
                    emit(sym((b0 >> 2) & 0x3F))
                    emit(sym((b0 << 4) & 0x3F))
                    out.append(equals)
                    out.append(equals)
                } else if rem == 2 {
                    let b0 = UInt32(truncatingIfNeeded: src.advanced(by: i).pointee)
                    let b1 = UInt32(truncatingIfNeeded: src.advanced(by: i + 1).pointee)
                    let pair = (b0 << 8) | b1
                    emit(sym((pair >> 10) & 0x3F))
                    emit(sym((pair >> 4) & 0x3F))
                    emit(sym((pair << 2) & 0x3F))
                    out.append(equals)
                }
            }
        }
    }

    private static func appendUInt64(_ value: UInt64, to out: inout [UInt8]) {
        if value == 0 { out.append(0x30); return }
        var buf: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                  UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
            (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var v = value
        var idx = 20
        withUnsafeMutableBytes(of: &buf) { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            while v > 0 {
                idx -= 1
                ptr.advanced(by: idx).pointee = UInt8(truncatingIfNeeded: 0x30 &+ (v % 10))
                v /= 10
            }
            out.append(contentsOf: UnsafeBufferPointer(start: ptr.advanced(by: idx), count: 20 - idx))
        }
    }

    private static func appendInt(_ value: Int, to out: inout [UInt8]) {
        if value < 0 {
            out.append(UInt8(ascii: "-"))
            appendUInt64(value == Int.min ? UInt64(truncatingIfNeeded: Int.max) &+ 1 : UInt64(truncatingIfNeeded: -value), to: &out)
        } else {
            appendUInt64(UInt64(truncatingIfNeeded: value), to: &out)
        }
    }

    private enum DecodeResult {
        case event(LoopbackForwardEvent?)
        case fallback
    }

    /// Fast single-pass decoder for `loopback-{data,credit,eof,closed}` lines; returns `nil` for unknown/malformed lines.
    static func decode(name: String, line: Data) -> LoopbackForwardEvent? {
        guard name == "loopback-data" || name == "loopback-credit"
            || name == "loopback-eof" || name == "loopback-closed" else { return nil }
        let fast = line.withUnsafeBytes { raw -> DecodeResult in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count >= 2 else {
                return .event(nil)
            }
            var cursor = DaemonJSONCursor(base: base, count: raw.count)
            return scanEvent(name: name, cursor: &cursor)
        }
        switch fast {
        case .event(let event): return event
        case .fallback: return decodeFallback(name: name, line: line)
        }
    }

    private static func scanEvent(name: String, cursor: inout DaemonJSONCursor) -> DecodeResult {
        cursor.skipSpace()
        guard cursor.current == DaemonJSONCursor.openBrace else { return .event(nil) }
        cursor.index += 1
        cursor.skipSpace()
        if cursor.current == DaemonJSONCursor.closeBrace {
            cursor.index += 1
            cursor.skipSpace()
            return .event(nil)
        }

        var stream: UInt64?
        var dataRange: Range<Int>?
        var dataEscaped = false
        var bytesCount: Int?
        var errorText: String?
        var seen: UInt8 = 0

        while cursor.index < cursor.count {
            cursor.skipSpace()
            guard let key = cursor.scanPlainASCIIString() else { return .fallback }
            cursor.skipSpace()
            guard cursor.current == DaemonJSONCursor.colon else { return .event(nil) }
            cursor.index += 1
            cursor.skipSpace()

            if cursor.equals(key, "stream") {
                guard seen & 1 == 0 else { return .fallback }
                seen |= 1
                guard let value = cursor.scanUInt64() else { return .fallback }
                stream = value
            } else if cursor.equals(key, "data") {
                guard seen & 2 == 0 else { return .fallback }
                seen |= 2
                if cursor.current == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return .event(nil) }
                } else if cursor.current == DaemonJSONCursor.quote {
                    let saved = cursor.index
                    if let plain = cursor.scanPlainASCIIString() {
                        dataRange = plain
                    } else {
                        cursor.index = saved
                        let bodyStart = cursor.index + 1
                        guard cursor.skipString() else { return .fallback }
                        dataRange = bodyStart..<(cursor.index - 1)
                        dataEscaped = true
                    }
                } else {
                    return .fallback
                }
            } else if cursor.equals(key, "bytes") {
                guard seen & 4 == 0 else { return .fallback }
                seen |= 4
                if cursor.current == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return .event(nil) }
                } else if let value = cursor.scanInt() {
                    bytesCount = value
                } else {
                    return .fallback
                }
            } else if cursor.equals(key, "error") {
                guard seen & 8 == 0 else { return .fallback }
                seen |= 8
                if cursor.current == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return .event(nil) }
                } else if let decoded = cursor.decodeString() {
                    errorText = decoded
                } else {
                    return .fallback
                }
            } else {
                guard cursor.skipValue(depth: 1) else { return .fallback }
            }

            cursor.skipSpace()
            let sep = cursor.current
            if sep == DaemonJSONCursor.comma { cursor.index += 1; continue }
            if sep == DaemonJSONCursor.closeBrace { cursor.index += 1; break }
            return .event(nil)
        }

        cursor.skipSpace()
        guard cursor.isAtEnd, let stream else { return .event(nil) }
        switch name {
        case "loopback-data":
            guard let dataRange else { return .event(nil) }
            if !dataEscaped, let decoded = decodeBase64(base: cursor.base, range: dataRange) {
                return .event(.data(stream: stream, bytes: decoded))
            }
            return .fallback
        case "loopback-credit":
            guard let bytesCount, bytesCount > 0 else { return .event(nil) }
            return .event(.credit(stream: stream, bytes: bytesCount))
        case "loopback-eof":
            return .event(.eof(stream: stream))
        case "loopback-closed":
            return .event(.closed(stream: stream, error: errorText))
        default:
            return .event(nil)
        }
    }

    private static func decodeBase64(base: UnsafePointer<UInt8>, range: Range<Int>) -> Data? {
        let count = range.count
        if count == 0 { return Data() }
        guard count % 4 == 0 else { return nil }
        let equals = UInt8(ascii: "=")
        var pad = 0
        if base.advanced(by: range.upperBound - 1).pointee == equals { pad = 1 }
        if pad == 1, base.advanced(by: range.upperBound - 2).pointee == equals { pad = 2 }
        let outCount = (count / 4) * 3 - pad
        guard let raw = malloc(outCount) else { return nil }
        let dst = raw.assumingMemoryBound(to: UInt8.self)
        let ok: Bool = sextetTable.withUnsafeBufferPointer { lutBuf -> Bool in
            guard let lut = lutBuf.baseAddress else { return false }
            @inline(__always)
            func sx(_ pos: Int) -> UInt8 {
                lut.advanced(by: Int(truncatingIfNeeded: base.advanced(by: pos).pointee)).pointee
            }
            var outIdx = 0
            var pos = range.lowerBound
            let lastQuad = range.upperBound - 4
            while pos < lastQuad {
                let q0 = sx(pos), q1 = sx(pos + 1), q2 = sx(pos + 2), q3 = sx(pos + 3)
                if (q0 | q1 | q2 | q3) == invalidSextet { return false }
                let v = (UInt32(truncatingIfNeeded: q0) << 18) | (UInt32(truncatingIfNeeded: q1) << 12)
                    | (UInt32(truncatingIfNeeded: q2) << 6) | UInt32(truncatingIfNeeded: q3)
                dst.advanced(by: outIdx).pointee = UInt8(truncatingIfNeeded: v >> 16)
                dst.advanced(by: outIdx + 1).pointee = UInt8(truncatingIfNeeded: v >> 8)
                dst.advanced(by: outIdx + 2).pointee = UInt8(truncatingIfNeeded: v)
                outIdx += 3
                pos += 4
            }
            let c2 = base.advanced(by: pos + 2).pointee
            let c3 = base.advanced(by: pos + 3).pointee
            let q0 = sx(pos), q1 = sx(pos + 1)
            let q2 = pad == 2 ? 0 : sx(pos + 2)
            let q3 = pad >= 1 ? 0 : sx(pos + 3)
            if q0 == invalidSextet || q1 == invalidSextet || q2 == invalidSextet || q3 == invalidSextet { return false }
            if pad == 2 && (c2 != equals || c3 != equals) { return false }
            if pad == 1 && c3 != equals { return false }
            let v = (UInt32(truncatingIfNeeded: q0) << 18) | (UInt32(truncatingIfNeeded: q1) << 12)
                | (UInt32(truncatingIfNeeded: q2) << 6) | UInt32(truncatingIfNeeded: q3)
            dst.advanced(by: outIdx).pointee = UInt8(truncatingIfNeeded: v >> 16); outIdx += 1
            if pad < 2 { dst.advanced(by: outIdx).pointee = UInt8(truncatingIfNeeded: v >> 8); outIdx += 1 }
            if pad < 1 { dst.advanced(by: outIdx).pointee = UInt8(truncatingIfNeeded: v); outIdx += 1 }
            return outIdx == outCount
        }
        guard ok else { free(raw); return nil }
        return Data(bytesNoCopy: raw, count: outCount, deallocator: .free)
    }

    private struct FallbackRaw: Decodable {
        var stream: UInt64
        var data: String?
        var bytes: Int?
        var error: String?
    }

    private static func decodeFallback(name: String, line: Data) -> LoopbackForwardEvent? {
        guard let raw = try? JSONCoders.decode(FallbackRaw.self, from: line) else { return nil }
        switch name {
        case "loopback-data":
            guard let text = raw.data, let bytes = Data(base64Encoded: text) else { return nil }
            return .data(stream: raw.stream, bytes: bytes)
        case "loopback-credit":
            guard let bytes = raw.bytes, bytes > 0 else { return nil }
            return .credit(stream: raw.stream, bytes: bytes)
        case "loopback-eof":
            return .eof(stream: raw.stream)
        case "loopback-closed":
            return .closed(stream: raw.stream, error: raw.error)
        default:
            return nil
        }
    }
}
