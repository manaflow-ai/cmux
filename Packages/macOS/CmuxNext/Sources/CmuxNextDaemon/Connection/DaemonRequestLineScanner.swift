import Foundation

/// Single-pass zero-DOM UTF-8 scanners for outgoing daemon request lines (`mayNameStandIn`,
/// `standInReference`) and `SlowRequestLog.ids(in:)`.
nonisolated struct DaemonRequestLineScanner {
    init() {}

    private static let standInFloorBytes: [UInt8] = Array("4611686018427387904".utf8)

    /// Contiguous-pointer fast pass for `DaemonRequestExecutor.mayNameStandIn(_:)`.
    static func mayNameStandIn(_ line: Data) -> Bool {
        line.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count >= 19 else {
                return false
            }
            let count = raw.count
            return standInFloorBytes.withUnsafeBufferPointer { floorBuf -> Bool in
                guard let floor = floorBuf.baseAddress else { return false }
                var length = 0
                var order = 0
                var i = 0
                while i < count {
                    let byte = base.advanced(by: i).pointee
                    if byte >= 0x30 && byte <= 0x39 {
                        if length < 19 && order == 0 {
                            let target = floor.advanced(by: length).pointee
                            if byte < target { order = -1 } else if byte > target { order = 1 }
                        }
                        length += 1
                    } else {
                        if length > 19 || (length == 19 && order >= 0) { return true }
                        length = 0
                        order = 0
                    }
                    i += 1
                }
                return length > 19 || (length == 19 && order >= 0)
            }
        }
    }

    enum StandInScanOutcome {
        case exact(String?)
        case fallback
    }

    /// Single-pass zero-DOM scan for `DaemonRequestExecutor.standInReference(inLine:)`.
    /// Falls back to `JSONSerialization` only on 2+ stand-in hits (for lexicographic key-sort tie-breaking),
    /// escaped keys, floats/negatives under a pane/surface key, or nesting >64.
    static func scanStandInReference(inLine line: Data) -> StandInScanOutcome {
        line.withUnsafeBytes { raw -> StandInScanOutcome in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), !raw.isEmpty else {
                return .exact(nil)
            }
            var cursor = DaemonJSONCursor(base: base, count: raw.count)
            var hitCount = 0
            var firstHitKey: Range<Int>?
            var firstHitValue: UInt64 = 0
            var needsFallback = false

            func walk(depth: Int, keyRange: Range<Int>?) -> Bool {
                guard depth <= DaemonJSONCursor.maxDepth else { needsFallback = true; return false }
                cursor.skipSpace()
                let c = cursor.current
                if c == DaemonJSONCursor.openBrace {
                    cursor.index += 1
                    cursor.skipSpace()
                    if cursor.current == DaemonJSONCursor.closeBrace { cursor.index += 1; return true }
                    while cursor.index < cursor.count {
                        cursor.skipSpace()
                        guard let key = cursor.scanPlainASCIIString() else { needsFallback = true; return false }
                        cursor.skipSpace()
                        guard cursor.current == DaemonJSONCursor.colon else { return false }
                        cursor.index += 1
                        guard walk(depth: depth + 1, keyRange: key) else { return false }
                        cursor.skipSpace()
                        let sep = cursor.current
                        if sep == DaemonJSONCursor.comma { cursor.index += 1; continue }
                        if sep == DaemonJSONCursor.closeBrace { cursor.index += 1; return true }
                        return false
                    }
                    return false
                }
                if c == DaemonJSONCursor.openBracket {
                    cursor.index += 1
                    cursor.skipSpace()
                    if cursor.current == DaemonJSONCursor.closeBracket { cursor.index += 1; return true }
                    while cursor.index < cursor.count {
                        guard walk(depth: depth + 1, keyRange: keyRange) else { return false }
                        cursor.skipSpace()
                        let sep = cursor.current
                        if sep == DaemonJSONCursor.comma { cursor.index += 1; continue }
                        if sep == DaemonJSONCursor.closeBracket { cursor.index += 1; return true }
                        return false
                    }
                    return false
                }
                if let keyRange, namesPaneOrSurface(base: cursor.base, range: keyRange),
                   (c >= 0x30 && c <= 0x39) || c == UInt8(ascii: "-") {
                    let saved = cursor.index
                    if c != UInt8(ascii: "-"), let value = cursor.scanUInt64() {
                        if value >= ProvisionalPane.firstHandle {
                            hitCount += 1
                            if hitCount == 1 { firstHitKey = keyRange; firstHitValue = value }
                            else { needsFallback = true; return false }
                        }
                        return true
                    }
                    cursor.index = saved
                    guard cursor.skipNumber() else { return false }
                    needsFallback = true
                    return false
                }
                return cursor.skipValue(depth: depth)
            }

            guard walk(depth: 0, keyRange: nil) else { return needsFallback ? .fallback : .exact(nil) }
            cursor.skipSpace()
            guard cursor.isAtEnd else { return .exact(nil) }
            if let key = firstHitKey { return .exact("\(cursor.string(key))=\(firstHitValue)") }
            return .exact(nil)
        }
    }

    /// Zero-alloc ASCII case-insensitive match for `pane`, `surface`, `target`, or `anchor`.
    static func namesPaneOrSurface(base: UnsafePointer<UInt8>, range: Range<Int>) -> Bool {
        let len = range.count
        guard len >= 4 else { return false }
        let start = base.advanced(by: range.lowerBound)
        @inline(__always)
        func lower(_ i: Int) -> UInt8 {
            let b = start.advanced(by: i).pointee
            return (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
        }
        if len == 6 {
            if lower(0) == 0x74 && lower(1) == 0x61 && lower(2) == 0x72 && lower(3) == 0x67 && lower(4) == 0x65 && lower(5) == 0x74 { return true }
            if lower(0) == 0x61 && lower(1) == 0x6E && lower(2) == 0x63 && lower(3) == 0x68 && lower(4) == 0x6F && lower(5) == 0x72 { return true }
        }
        var i = 0
        while i + 4 <= len {
            let b0 = lower(i)
            if b0 == 0x70 && lower(i + 1) == 0x61 && lower(i + 2) == 0x6E && lower(i + 3) == 0x65 { return true }
            if b0 == 0x73 && i + 7 <= len && lower(i + 1) == 0x75 && lower(i + 2) == 0x72
                && lower(i + 3) == 0x66 && lower(i + 4) == 0x61 && lower(i + 5) == 0x63 && lower(i + 6) == 0x65 { return true }
            i += 1
        }
        return false
    }

    enum SlowIDsOutcome {
        case exact([SlowRequestLog.LoggedID])
        case fallback
    }

    private struct SlowIDSlots {
        var workspace: String?
        var screen: String?
        var pane: String?
        var surface: String?
        var tab: String?
        var terminal: String?
        var group: String?
        var profile: String?
        var seen: UInt16 = 0

        mutating func scanIfMatching(key: Range<Int>, cursor: inout DaemonJSONCursor, depth: Int) -> Bool? {
            if cursor.equals(key, "workspace") { return Self.readSlot(seen: &seen, bit: 1, into: &workspace, cursor: &cursor, depth: depth) }
            if cursor.equals(key, "screen") { return Self.readSlot(seen: &seen, bit: 2, into: &screen, cursor: &cursor, depth: depth) }
            if cursor.equals(key, "pane") { return Self.readSlot(seen: &seen, bit: 4, into: &pane, cursor: &cursor, depth: depth) }
            if cursor.equals(key, "surface") { return Self.readSlot(seen: &seen, bit: 8, into: &surface, cursor: &cursor, depth: depth) }
            if cursor.equals(key, "tab") { return Self.readSlot(seen: &seen, bit: 16, into: &tab, cursor: &cursor, depth: depth) }
            if cursor.equals(key, "terminal") { return Self.readSlot(seen: &seen, bit: 32, into: &terminal, cursor: &cursor, depth: depth) }
            if cursor.equals(key, "group") { return Self.readSlot(seen: &seen, bit: 64, into: &group, cursor: &cursor, depth: depth) }
            if cursor.equals(key, "profile") { return Self.readSlot(seen: &seen, bit: 128, into: &profile, cursor: &cursor, depth: depth) }
            return nil
        }

        private static func readSlot(seen: inout UInt16, bit: UInt16, into slot: inout String?, cursor: inout DaemonJSONCursor, depth: Int) -> Bool {
            guard seen & bit == 0 else { return false }
            seen |= bit
            return DaemonRequestLineScanner.scanSlowIDValue(&cursor, into: &slot, depth: depth)
        }

        func loggedIDs() -> [SlowRequestLog.LoggedID] {
            var found: [SlowRequestLog.LoggedID] = []
            if let v = workspace { found.append(SlowRequestLog.LoggedID(key: "workspace", value: v)) }
            if let v = screen { found.append(SlowRequestLog.LoggedID(key: "screen", value: v)) }
            if let v = pane { found.append(SlowRequestLog.LoggedID(key: "pane", value: v)) }
            if let v = surface { found.append(SlowRequestLog.LoggedID(key: "surface", value: v)) }
            if let v = tab { found.append(SlowRequestLog.LoggedID(key: "tab", value: v)) }
            if let v = terminal { found.append(SlowRequestLog.LoggedID(key: "terminal", value: v)) }
            if let v = group { found.append(SlowRequestLog.LoggedID(key: "group", value: v)) }
            if let v = profile { found.append(SlowRequestLog.LoggedID(key: "profile", value: v)) }
            return found
        }
    }

    /// Single-pass zero-DOM scanner for `SlowRequestLog.ids(in:)`.
    static func scanSlowRequestIDs(in line: Data) -> SlowIDsOutcome {
        line.withUnsafeBytes { raw -> SlowIDsOutcome in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count >= 2 else { return .exact([]) }
            var cursor = DaemonJSONCursor(base: base, count: raw.count)
            return scanSlowIDsObject(&cursor)
        }
    }

    private static func scanSlowIDsObject(_ cursor: inout DaemonJSONCursor) -> SlowIDsOutcome {
        cursor.skipSpace()
        guard cursor.current == DaemonJSONCursor.openBrace else { return .exact([]) }
        cursor.index += 1
        cursor.skipSpace()
        if cursor.current == DaemonJSONCursor.closeBrace { cursor.index += 1; cursor.skipSpace(); return .exact([]) }

        var topSlots = SlowIDSlots()
        var paramsSlots = SlowIDSlots()
        var sawProtocol = false
        var sawParams = false
        var paramsValid = false

        while cursor.index < cursor.count {
            cursor.skipSpace()
            guard let key = cursor.scanPlainASCIIString() else { return .fallback }
            cursor.skipSpace()
            guard cursor.current == DaemonJSONCursor.colon else { return .exact([]) }
            cursor.index += 1
            cursor.skipSpace()

            if cursor.equals(key, "protocol") {
                if sawProtocol { return .fallback }
                sawProtocol = true
                guard cursor.skipValue(depth: 1) else { return .fallback }
            } else if cursor.equals(key, "params") {
                if sawParams { return .fallback }
                sawParams = true
                if cursor.current == DaemonJSONCursor.openBrace {
                    guard scanSlowIDsFlat(&cursor, into: &paramsSlots, depth: 2) else { return .fallback }
                    paramsValid = true
                } else {
                    guard cursor.skipValue(depth: 1) else { return .fallback }
                }
            } else if let matched = topSlots.scanIfMatching(key: key, cursor: &cursor, depth: 1) {
                guard matched else { return .fallback }
            } else {
                guard cursor.skipValue(depth: 1) else { return .fallback }
            }

            cursor.skipSpace()
            let sep = cursor.current
            if sep == DaemonJSONCursor.comma { cursor.index += 1; continue }
            if sep == DaemonJSONCursor.closeBrace { cursor.index += 1; break }
            return .exact([])
        }

        cursor.skipSpace()
        guard cursor.isAtEnd else { return .exact([]) }
        if sawProtocol { return .exact(paramsValid ? paramsSlots.loggedIDs() : []) }
        return .exact(topSlots.loggedIDs())
    }

    private static func scanSlowIDsFlat(_ cursor: inout DaemonJSONCursor, into slots: inout SlowIDSlots, depth: Int) -> Bool {
        cursor.index += 1
        cursor.skipSpace()
        if cursor.current == DaemonJSONCursor.closeBrace { cursor.index += 1; return true }
        while cursor.index < cursor.count {
            cursor.skipSpace()
            guard let key = cursor.scanPlainASCIIString() else { return false }
            cursor.skipSpace()
            guard cursor.current == DaemonJSONCursor.colon else { return false }
            cursor.index += 1
            cursor.skipSpace()
            if let matched = slots.scanIfMatching(key: key, cursor: &cursor, depth: depth) {
                guard matched else { return false }
            } else {
                guard cursor.skipValue(depth: depth) else { return false }
            }
            cursor.skipSpace()
            let sep = cursor.current
            if sep == DaemonJSONCursor.comma { cursor.index += 1; continue }
            if sep == DaemonJSONCursor.closeBrace { cursor.index += 1; return true }
            return false
        }
        return false
    }

    fileprivate static func scanSlowIDValue(_ cursor: inout DaemonJSONCursor, into slot: inout String?, depth: Int) -> Bool {
        let c = cursor.current
        if c == DaemonJSONCursor.quote {
            let saved = cursor.index
            if let range = cursor.scanPlainASCIIString() {
                if DaemonUTF8Formatters.isPublicIDBytes(cursor.base, range) { slot = "\"\(cursor.string(range))\"" }
                return true
            }
            cursor.index = saved
            guard let decoded = cursor.decodeString() else { return false }
            if DaemonUTF8Formatters.isPublicID(decoded) { slot = "\"\(decoded)\"" }
            return true
        }
        if c >= 0x30 && c <= 0x39 {
            let saved = cursor.index
            if let whole = cursor.scanUInt64() { slot = String(whole); return true }
            cursor.index = saved
            return false
        }
        if c == UInt8(ascii: "-") { return false }
        return cursor.skipValue(depth: depth)
    }
}
