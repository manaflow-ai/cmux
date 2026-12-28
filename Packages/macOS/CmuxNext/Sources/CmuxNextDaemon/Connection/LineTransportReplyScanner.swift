import Foundation

/// Single-pass zero-DOM UTF-8 byte scanner for `ok: true` daemon RPC responses (`LineTransport.route`).
///
/// Extracts `{id, linesWrittenBeforeRead}` directly from raw UTF-8 wire bytes for both legacy numeric `id`
/// replies (`{"id":1,"ok":true,"data":{...}}`) and `cmux.protocol/2` decimal-string `id` replies
/// (`{"protocol":"cmux.protocol/2","type":"response","id":"1","ok":true,"result":{...}}`) without running
/// Foundation `JSONDecoder` over the response payload.
///
/// Returns `nil` for errors (`ok: false`), push events, streams, refusals, duplicate routing keys,
/// escaped routing keys, deep nesting (>64), or malformed JSON so callers fall back cleanly to
/// `JSONDecoder.decode(LineTransport.Envelope.self, from:)`.
nonisolated struct LineTransportReplyScanner {
    struct OkReply: Equatable, Sendable {
        var id: UInt64?
        var linesWrittenBeforeRead: UInt64?
    }

    init() {}

    static func scan(_ line: Data) -> OkReply? {
        line.withUnsafeBytes { raw -> OkReply? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count >= 2 else { return nil }
            var cursor = DaemonJSONCursor(base: base, count: raw.count)
            return scan(&cursor)
        }
    }

    private static func scan(_ cursor: inout DaemonJSONCursor) -> OkReply? {
        cursor.skipSpace()
        guard cursor.current == DaemonJSONCursor.openBrace else { return nil }
        cursor.index += 1
        cursor.skipSpace()
        if cursor.current == DaemonJSONCursor.closeBrace { return nil }

        var sawID = false
        var replyID: UInt64?
        var sawOK = false
        var isOK = false
        var sawData = false
        var linesWrittenBeforeRead: UInt64?
        var sawEvent = false
        var sawType = false

        while cursor.index < cursor.count {
            cursor.skipSpace()
            guard let key = cursor.scanPlainASCIIString() else { return nil }
            cursor.skipSpace()
            guard cursor.current == DaemonJSONCursor.colon else { return nil }
            cursor.index += 1
            cursor.skipSpace()

            if cursor.equals(key, "ok") {
                if sawOK { return nil }
                sawOK = true
                guard let value = cursor.scanBool(), value else { return nil }
                isOK = true
            } else if cursor.equals(key, "id") {
                if sawID { return nil }
                sawID = true
                let c = cursor.current
                if c == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return nil }
                } else if c == DaemonJSONCursor.quote {
                    let saved = cursor.index
                    if let parsed = cursor.scanDecimalStringUInt64() {
                        replyID = parsed
                    } else {
                        cursor.index = saved
                        guard cursor.skipString() else { return nil }
                    }
                } else if c >= 0x30 && c <= 0x39 {
                    let saved = cursor.index
                    if let parsed = cursor.scanUInt64() {
                        replyID = parsed
                    } else {
                        cursor.index = saved
                        guard cursor.skipNumber() else { return nil }
                    }
                } else {
                    guard cursor.skipValue(depth: 1) else { return nil }
                }
            } else if cursor.equals(key, "data") {
                if sawData { return nil }
                sawData = true
                if cursor.current == DaemonJSONCursor.openBrace {
                    guard let scanned = scanDataForBarrier(&cursor) else { return nil }
                    linesWrittenBeforeRead = scanned
                } else {
                    guard cursor.skipValue(depth: 1) else { return nil }
                }
            } else if cursor.equals(key, "event") {
                if sawEvent { return nil }
                sawEvent = true
                if cursor.current == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return nil }
                } else {
                    return nil
                }
            } else if cursor.equals(key, "type") {
                if sawType { return nil }
                sawType = true
                if cursor.current == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return nil }
                } else if let value = cursor.scanPlainASCIIString() {
                    if cursor.equals(value, "stream_item") || cursor.equals(value, "stream_end")
                        || cursor.equals(value, "refused") {
                        return nil
                    }
                } else {
                    return nil
                }
            } else {
                guard cursor.skipValue(depth: 1) else { return nil }
            }

            cursor.skipSpace()
            let sep = cursor.current
            if sep == DaemonJSONCursor.comma { cursor.index += 1; continue }
            if sep == DaemonJSONCursor.closeBrace { cursor.index += 1; break }
            return nil
        }

        cursor.skipSpace()
        guard cursor.isAtEnd, isOK else { return nil }
        return OkReply(id: replyID, linesWrittenBeforeRead: linesWrittenBeforeRead)
    }

    /// Scans a top-level `data` object for `lines_written_before_read: UInt64?` while validating its contents.
    /// Returns `.some(lines)` on valid JSON, or `nil` to fall back to `JSONDecoder` (e.g. duplicate key or invalid JSON).
    private static func scanDataForBarrier(_ cursor: inout DaemonJSONCursor) -> UInt64?? {
        guard cursor.current == DaemonJSONCursor.openBrace else { return nil }
        cursor.index += 1
        cursor.skipSpace()
        if cursor.current == DaemonJSONCursor.closeBrace {
            cursor.index += 1
            return .some(nil)
        }

        var sawLines = false
        var lines: UInt64?
        var barrierDecodeFailed = false

        while cursor.index < cursor.count {
            cursor.skipSpace()
            let keyStart = cursor.index
            if let key = cursor.scanPlainASCIIString(), cursor.equals(key, "lines_written_before_read") {
                if sawLines { return nil }
                sawLines = true
                cursor.skipSpace()
                guard cursor.current == DaemonJSONCursor.colon else { return nil }
                cursor.index += 1
                cursor.skipSpace()
                if cursor.current == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return nil }
                } else if cursor.current >= 0x30 && cursor.current <= 0x39 {
                    let saved = cursor.index
                    if let parsed = cursor.scanUInt64() {
                        lines = parsed
                    } else {
                        cursor.index = saved
                        guard cursor.skipNumber() else { return nil }
                        barrierDecodeFailed = true
                    }
                } else {
                    guard cursor.skipValue(depth: 2) else { return nil }
                    barrierDecodeFailed = true
                }
            } else {
                cursor.index = keyStart
                guard cursor.skipString() else { return nil }
                cursor.skipSpace()
                guard cursor.current == DaemonJSONCursor.colon else { return nil }
                cursor.index += 1
                guard cursor.skipValue(depth: 2) else { return nil }
            }

            cursor.skipSpace()
            let sep = cursor.current
            if sep == DaemonJSONCursor.comma { cursor.index += 1; continue }
            if sep == DaemonJSONCursor.closeBrace {
                cursor.index += 1
                return .some(barrierDecodeFailed ? nil : lines)
            }
            return nil
        }
        return nil
    }
}
