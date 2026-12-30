import Foundation

/// Single-pass zero-DOM UTF-8 byte scanners for hot `AgentSessionAttachClient` JSON frames.
///
/// Replaces Foundation `JSONSerialization.jsonObject` / `data(withJSONObject:)` round-trips on:
/// - Every `agent-session-*` push event (`surface(of:)`)
/// - Every attach RPC response (`data(of:)`, slicing validated `{...}` / `[...]` bytes directly)
/// - Simple top-level string fields (`restart` on `agent-session-credentials`)
nonisolated struct AgentSessionWireScanner {
    init() {}

    private enum SurfaceScanResult {
        case exact(UInt64?)
        case fallback
    }

    private enum DataSliceResult {
        case slice(Data)
        case empty
        case fallback
    }

    private enum StringFieldResult {
        case value(String?)
        case fallback
    }

    /// Reads top-level `"surface"` as `UInt64`, matching `JSONSerialization` + `NSNumber.uint64Value`.
    static func surface(of line: Data) -> UInt64? {
        let result = line.withUnsafeBytes { raw -> SurfaceScanResult in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count >= 2 else {
                return .exact(nil)
            }
            var cursor = DaemonJSONCursor(base: base, count: raw.count)
            return scanSurface(&cursor)
        }
        switch result {
        case .exact(let value):
            return value
        case .fallback:
            return ((try? JSONSerialization.jsonObject(with: line)) as? [String: Any])?["surface"]
                .flatMap { ($0 as? NSNumber)?.uint64Value }
        }
    }

    /// Extracts the top-level `"data"` JSON object/array bytes directly from an `ok:true` response line.
    /// Returns `"{}"` when `"data"` is absent, primitive/null, or the line is invalid JSON.
    static func data(of line: Data) -> Data {
        let result = line.withUnsafeBytes { raw -> DataSliceResult in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count >= 2 else {
                return .empty
            }
            var cursor = DaemonJSONCursor(base: base, count: raw.count)
            return scanDataSlice(&cursor)
        }
        switch result {
        case .slice(let slice):
            return slice
        case .empty:
            return emptyObjectData
        case .fallback:
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let data = object["data"], JSONSerialization.isValidJSONObject(data),
                  let encoded = try? JSONSerialization.data(withJSONObject: data) else { return emptyObjectData }
            return encoded
        }
    }

    /// Reads one top-level string field (e.g. `"restart"`) without allocating a `JSONSerialization` dictionary.
    static func stringField(_ name: StaticString, in data: Data) -> String? {
        let result = data.withUnsafeBytes { raw -> StringFieldResult in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count >= 2 else {
                return .value(nil)
            }
            var cursor = DaemonJSONCursor(base: base, count: raw.count)
            return scanStringField(name, cursor: &cursor)
        }
        switch result {
        case .value(let value):
            return value
        case .fallback:
            let key = String(decoding: UnsafeBufferPointer(start: name.utf8Start, count: name.utf8CodeUnitCount), as: UTF8.self)
            return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?[key] as? String
        }
    }

    private static let emptyObjectData = Data("{}".utf8)

    private static func scanSurface(_ cursor: inout DaemonJSONCursor) -> SurfaceScanResult {
        cursor.skipSpace()
        guard cursor.current == DaemonJSONCursor.openBrace else { return .exact(nil) }
        cursor.index += 1
        cursor.skipSpace()
        if cursor.current == DaemonJSONCursor.closeBrace {
            cursor.index += 1
            cursor.skipSpace()
            return cursor.isAtEnd ? .exact(nil) : .exact(nil)
        }

        var sawSurface = false
        var surfaceValue: UInt64?
        var needsFallback = false

        while cursor.index < cursor.count {
            cursor.skipSpace()
            let keyStart = cursor.index
            let isSurfaceKey: Bool
            if let key = cursor.scanPlainASCIIString() {
                isSurfaceKey = cursor.equals(key, "surface")
            } else {
                cursor.index = keyStart
                guard cursor.skipString() else { return .fallback }
                needsFallback = true
                isSurfaceKey = false
            }
            cursor.skipSpace()
            guard cursor.current == DaemonJSONCursor.colon else { return .exact(nil) }
            cursor.index += 1
            cursor.skipSpace()

            if isSurfaceKey {
                if sawSurface { return .fallback }
                sawSurface = true
                let c = cursor.current
                if c >= 0x30 && c <= 0x39 {
                    let saved = cursor.index
                    if let parsed = cursor.scanUInt64() {
                        surfaceValue = parsed
                    } else {
                        cursor.index = saved
                        guard cursor.skipNumber() else { return .exact(nil) }
                        needsFallback = true
                    }
                } else if c == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return .exact(nil) }
                    surfaceValue = nil
                } else if c == DaemonJSONCursor.quote || c == DaemonJSONCursor.openBrace || c == DaemonJSONCursor.openBracket {
                    guard cursor.skipValue(depth: 1) else { return .fallback }
                    surfaceValue = nil
                } else {
                    // Negative, float, or bool (`NSNumber.uint64Value` semantics): defer to JSONSerialization.
                    return .fallback
                }
            } else {
                guard cursor.skipValue(depth: 1) else { return .fallback }
            }

            cursor.skipSpace()
            let sep = cursor.current
            if sep == DaemonJSONCursor.comma { cursor.index += 1; continue }
            if sep == DaemonJSONCursor.closeBrace { cursor.index += 1; break }
            return .exact(nil)
        }

        cursor.skipSpace()
        guard cursor.isAtEnd else { return .exact(nil) }
        return needsFallback ? .fallback : .exact(surfaceValue)
    }

    private static func scanDataSlice(_ cursor: inout DaemonJSONCursor) -> DataSliceResult {
        cursor.skipSpace()
        guard cursor.current == DaemonJSONCursor.openBrace else { return .empty }
        cursor.index += 1
        cursor.skipSpace()
        if cursor.current == DaemonJSONCursor.closeBrace {
            cursor.index += 1
            cursor.skipSpace()
            return .empty
        }

        var sawData = false
        var dataRange: Range<Int>?

        while cursor.index < cursor.count {
            cursor.skipSpace()
            let keyStart = cursor.index
            let isDataKey: Bool
            if let key = cursor.scanPlainASCIIString() {
                isDataKey = cursor.equals(key, "data")
            } else {
                cursor.index = keyStart
                guard cursor.skipString() else { return .fallback }
                return .fallback
            }
            cursor.skipSpace()
            guard cursor.current == DaemonJSONCursor.colon else { return .empty }
            cursor.index += 1
            cursor.skipSpace()

            if isDataKey {
                if sawData { return .fallback }
                sawData = true
                let c = cursor.current
                if c == DaemonJSONCursor.openBrace || c == DaemonJSONCursor.openBracket {
                    guard let range = cursor.scanContainerRange(depth: 1) else { return .fallback }
                    dataRange = range
                } else {
                    guard cursor.skipValue(depth: 1) else { return .fallback }
                    dataRange = nil
                }
            } else {
                guard cursor.skipValue(depth: 1) else { return .fallback }
            }

            cursor.skipSpace()
            let sep = cursor.current
            if sep == DaemonJSONCursor.comma { cursor.index += 1; continue }
            if sep == DaemonJSONCursor.closeBrace { cursor.index += 1; break }
            return .empty
        }

        cursor.skipSpace()
        guard cursor.isAtEnd, let range = dataRange else { return .empty }
        return .slice(cursor.data(range))
    }

    private static func scanStringField(_ name: StaticString, cursor: inout DaemonJSONCursor) -> StringFieldResult {
        cursor.skipSpace()
        guard cursor.current == DaemonJSONCursor.openBrace else { return .value(nil) }
        cursor.index += 1
        cursor.skipSpace()
        if cursor.current == DaemonJSONCursor.closeBrace {
            cursor.index += 1
            cursor.skipSpace()
            return .value(nil)
        }

        var sawKey = false
        var found: String?

        while cursor.index < cursor.count {
            cursor.skipSpace()
            let keyStart = cursor.index
            let matches: Bool
            if let key = cursor.scanPlainASCIIString() {
                matches = cursor.equals(key, name)
            } else {
                cursor.index = keyStart
                guard cursor.skipString() else { return .fallback }
                return .fallback
            }
            cursor.skipSpace()
            guard cursor.current == DaemonJSONCursor.colon else { return .value(nil) }
            cursor.index += 1
            cursor.skipSpace()

            if matches {
                if sawKey { return .fallback }
                sawKey = true
                if cursor.current == DaemonJSONCursor.quote {
                    guard let decoded = cursor.decodeString() else { return .fallback }
                    found = decoded
                } else {
                    guard cursor.skipValue(depth: 1) else { return .fallback }
                    found = nil
                }
            } else {
                guard cursor.skipValue(depth: 1) else { return .fallback }
            }

            cursor.skipSpace()
            let sep = cursor.current
            if sep == DaemonJSONCursor.comma { cursor.index += 1; continue }
            if sep == DaemonJSONCursor.closeBrace { cursor.index += 1; break }
            return .value(nil)
        }

        cursor.skipSpace()
        return cursor.isAtEnd ? .value(found) : .value(nil)
    }
}
