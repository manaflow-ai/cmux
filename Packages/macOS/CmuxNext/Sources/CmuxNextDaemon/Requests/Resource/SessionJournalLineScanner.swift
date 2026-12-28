import Foundation

/// Single-pass zero-DOM UTF-8 byte scanner for `session.journal.subscribe` stream lines.
///
/// Extracts `type`, `reason`, `cursor.{generation, revision}`, and the raw validated JSON byte slice
/// of `item` (when it is a JSON object or array) in one pass, replacing the previous double-parse
/// (`JSONDecoder` + `JSONSerialization.jsonObject` + `JSONSerialization.data(withJSONObject:)`).
nonisolated struct SessionJournalLineScanner {
    struct ParsedLine: Equatable, Sendable {
        var type: String
        var reason: String?
        var generation: String?
        var revision: UInt64?
        /// Validated JSON object/array bytes for `"item"`, or `nil` when absent / non-container.
        var item: Data?
    }

    init() {}

    /// Returns `nil` when the line cannot be handled on the fast path (e.g. duplicate keys, escaped keys,
    /// deep nesting >64, or invalid JSON) so the caller can fall back to the Foundation decoder.
    static func scan(_ line: Data) -> ParsedLine? {
        line.withUnsafeBytes { raw -> ParsedLine? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count >= 2 else { return nil }
            var cursor = DaemonJSONCursor(base: base, count: raw.count)
            return scan(&cursor)
        }
    }

    private static func scan(_ cursor: inout DaemonJSONCursor) -> ParsedLine? {
        cursor.skipSpace()
        guard cursor.current == DaemonJSONCursor.openBrace else { return nil }
        cursor.index += 1
        cursor.skipSpace()
        if cursor.current == DaemonJSONCursor.closeBrace { return nil }

        var sawType = false
        var typeValue: String?
        var sawReason = false
        var reasonValue: String?
        var sawCursor = false
        var generationValue: String?
        var revisionValue: UInt64?
        var sawItem = false
        var itemRange: Range<Int>?

        while cursor.index < cursor.count {
            cursor.skipSpace()
            guard let key = cursor.scanPlainASCIIString() else { return nil }
            cursor.skipSpace()
            guard cursor.current == DaemonJSONCursor.colon else { return nil }
            cursor.index += 1
            cursor.skipSpace()

            if cursor.equals(key, "type") {
                if sawType { return nil }
                sawType = true
                guard let decoded = cursor.decodeString() else { return nil }
                typeValue = decoded
            } else if cursor.equals(key, "reason") {
                if sawReason { return nil }
                sawReason = true
                if cursor.current == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return nil }
                } else {
                    guard let decoded = cursor.decodeString() else { return nil }
                    reasonValue = decoded
                }
            } else if cursor.equals(key, "cursor") {
                if sawCursor { return nil }
                sawCursor = true
                if cursor.current == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return nil }
                } else {
                    guard scanCursorObject(&cursor, generation: &generationValue, revision: &revisionValue) else {
                        return nil
                    }
                }
            } else if cursor.equals(key, "item") {
                if sawItem { return nil }
                sawItem = true
                let c = cursor.current
                if c == DaemonJSONCursor.openBrace || c == DaemonJSONCursor.openBracket {
                    guard let range = cursor.scanContainerRange(depth: 1) else { return nil }
                    itemRange = range
                } else {
                    guard cursor.skipValue(depth: 1) else { return nil }
                    itemRange = nil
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
        guard cursor.isAtEnd, let typeValue else { return nil }
        return ParsedLine(
            type: typeValue,
            reason: reasonValue,
            generation: generationValue,
            revision: revisionValue,
            item: itemRange.map(cursor.data)
        )
    }

    private static func scanCursorObject(
        _ cursor: inout DaemonJSONCursor,
        generation: inout String?,
        revision: inout UInt64?
    ) -> Bool {
        guard cursor.current == DaemonJSONCursor.openBrace else { return false }
        cursor.index += 1
        cursor.skipSpace()
        if cursor.current == DaemonJSONCursor.closeBrace {
            cursor.index += 1
            return true
        }

        var sawGeneration = false
        var sawRevision = false

        while cursor.index < cursor.count {
            cursor.skipSpace()
            guard let key = cursor.scanPlainASCIIString() else { return false }
            cursor.skipSpace()
            guard cursor.current == DaemonJSONCursor.colon else { return false }
            cursor.index += 1
            cursor.skipSpace()

            if cursor.equals(key, "generation") {
                if sawGeneration { return false }
                sawGeneration = true
                if cursor.current == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return false }
                } else {
                    guard let decoded = cursor.decodeString() else { return false }
                    generation = decoded
                }
            } else if cursor.equals(key, "revision") {
                if sawRevision { return false }
                sawRevision = true
                if cursor.current == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return false }
                } else if cursor.current == DaemonJSONCursor.quote {
                    let saved = cursor.index
                    if let parsed = cursor.scanDecimalStringUInt64() {
                        revision = parsed
                    } else {
                        cursor.index = saved
                        guard cursor.skipString() else { return false }
                        revision = nil
                    }
                } else {
                    return false
                }
            } else {
                guard cursor.skipValue(depth: 2) else { return false }
            }

            cursor.skipSpace()
            let sep = cursor.current
            if sep == DaemonJSONCursor.comma { cursor.index += 1; continue }
            if sep == DaemonJSONCursor.closeBrace { cursor.index += 1; return true }
            return false
        }
        return false
    }
}
