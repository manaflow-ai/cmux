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

    static func scan(_ line: Data) -> Route? {
        line.withUnsafeBytes { raw -> Route? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count >= 2 else { return nil }
            var cursor = DaemonJSONCursor(base: base, count: raw.count)
            return scan(&cursor)
        }
    }

    private static func scan(_ cursor: inout DaemonJSONCursor) -> Route? {
        cursor.skipSpace()
        guard cursor.current == DaemonJSONCursor.openBrace else { return nil }
        cursor.index += 1
        cursor.skipSpace()
        if cursor.current == DaemonJSONCursor.closeBrace { return nil }

        var sawEvent = false
        var eventRange: Range<Int>?
        var sawType = false
        var typeRange: Range<Int>?
        var sawStreamID = false
        var streamIDRange: Range<Int>?

        while cursor.index < cursor.count {
            cursor.skipSpace()
            guard let key = cursor.scanPlainASCIIString() else { return nil }
            cursor.skipSpace()
            guard cursor.current == DaemonJSONCursor.colon else { return nil }
            cursor.index += 1
            cursor.skipSpace()

            if cursor.equals(key, "event") {
                if sawEvent { return nil }
                sawEvent = true
                if cursor.current == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return nil }
                } else {
                    guard let value = cursor.scanPlainASCIIString() else { return nil }
                    eventRange = value
                }
            } else if cursor.equals(key, "type") {
                if sawType { return nil }
                sawType = true
                if cursor.current == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return nil }
                } else {
                    guard let value = cursor.scanPlainASCIIString() else { return nil }
                    typeRange = value
                }
            } else if cursor.equals(key, "stream_id") {
                if sawStreamID { return nil }
                sawStreamID = true
                if cursor.current == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return nil }
                } else {
                    guard let value = cursor.scanPlainASCIIString() else { return nil }
                    streamIDRange = value
                }
            } else if cursor.equals(key, "ok") || cursor.equals(key, "id") || cursor.equals(key, "error")
                        || cursor.equals(key, "error_code") || cursor.equals(key, "error_details")
                        || cursor.equals(key, "reason") || cursor.equals(key, "retryable") {
                return nil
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
        guard cursor.isAtEnd else { return nil }

        if let typeRange {
            if cursor.equals(typeRange, "stream_item") || cursor.equals(typeRange, "stream_end") {
                return .stream(streamID: streamIDRange.map(cursor.string))
            }
            return nil
        }
        if let eventRange {
            return .event(cursor.string(eventRange))
        }
        return nil
    }
}
