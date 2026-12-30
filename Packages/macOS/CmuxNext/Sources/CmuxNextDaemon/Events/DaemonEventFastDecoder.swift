import Foundation

/// Single-pass zero-DOM UTF-8 decoders for high-frequency `DaemonEvent` push lines.
///
/// Decodes flat/scalar daemon events without entering Foundation `JSONDecoder`. Returns `nil` for any
/// line needing the general `JSONDecoder` fallback (duplicate keys, escaped keys, invalid payloads, or depth >64).
nonisolated struct DaemonEventFastDecoder {
    init() {}

    static func decode(name: String, line: Data) -> DaemonEvent? {
        switch name {
        case "personal-changed": return .personalChanged
        case "daemon-shutdown": return .daemonShutdown
        default: break
        }
        return line.withUnsafeBytes { raw -> DaemonEvent? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count >= 2 else { return nil }
            var cursor = DaemonJSONCursor(base: base, count: raw.count)
            switch name {
            case "title-changed": return decodeTitleChanged(&cursor)
            case "scroll-changed": return decodeScrollChanged(&cursor)
            case "surface-resized": return decodeSurfaceResized(&cursor)
            case "surface-exited": return decodeSingleUInt64(&cursor, key: "surface").map { .surfaceExited(surface: SurfaceID(rawValue: $0)) }
            case "bell": return decodeSingleUInt64(&cursor, key: "surface").map { .bell(surface: SurfaceID(rawValue: $0)) }
            case "terminal-registry-changed": return decodeSingleUInt64(&cursor, key: "terminal_revision").map { .terminalRegistryChanged(revision: $0) }
            case "keybindings-changed": return decodeSingleUInt64(&cursor, key: "revision").map { .keybindingsChanged(revision: $0) }
            case "tree-changed": return decodeTreeChanged(&cursor)
            case "bookmarks-changed": return decodeBookmarksChanged(&cursor)
            case "history-changed": return decodeHistoryChanged(&cursor)
            case "agent-session-share-changed": return decodeSingleString(&cursor, key: "session").map { .agentSessionShareChanged(session: $0) }
            case "terminal-clipboard-read-cancelled": return decodeSingleString(&cursor, key: "request_id").map { .terminalClipboardReadCancelled(requestID: $0) }
            case "overflow": return decodeOverflow(&cursor)
            case "screen-device-changed": return decodeScreenDeviceChanged(&cursor)
            case "agent-presence-changed": return decodeAgentPresenceChanged(&cursor)
            default: return nil
            }
        }
    }

    @inline(__always)
    private static func scanObject(_ cursor: inout DaemonJSONCursor, field: (inout DaemonJSONCursor, Range<Int>) -> Bool) -> Bool {
        cursor.skipSpace()
        guard cursor.current == DaemonJSONCursor.openBrace else { return false }
        cursor.index += 1
        cursor.skipSpace()
        if cursor.current == DaemonJSONCursor.closeBrace { cursor.index += 1; cursor.skipSpace(); return cursor.isAtEnd }
        while cursor.index < cursor.count {
            cursor.skipSpace()
            guard let key = cursor.scanPlainASCIIString() else { return false }
            cursor.skipSpace()
            guard cursor.current == DaemonJSONCursor.colon else { return false }
            cursor.index += 1
            cursor.skipSpace()
            guard field(&cursor, key) else { return false }
            cursor.skipSpace()
            let sep = cursor.current
            if sep == DaemonJSONCursor.comma { cursor.index += 1; continue }
            if sep == DaemonJSONCursor.closeBrace { cursor.index += 1; break }
            return false
        }
        cursor.skipSpace()
        return cursor.isAtEnd
    }

    @inline(__always)
    private static func decodeOptionalString(_ cursor: inout DaemonJSONCursor, into slot: inout String?) -> Bool {
        if cursor.current == UInt8(ascii: "n") { return cursor.consumeNull() }
        guard let decoded = cursor.decodeString() else { return false }
        slot = decoded
        return true
    }

    @inline(__always)
    private static func decodeOptionalUInt64(_ cursor: inout DaemonJSONCursor, into slot: inout UInt64?) -> Bool {
        if cursor.current == UInt8(ascii: "n") { return cursor.consumeNull() }
        guard let parsed = cursor.scanUInt64() else { return false }
        slot = parsed
        return true
    }

    private static func decodeTitleChanged(_ cursor: inout DaemonJSONCursor) -> DaemonEvent? {
        var surface: UInt64?; var title: String?; var text: String?; var activity: String?; var seen: UInt8 = 0
        let ok = scanObject(&cursor) { c, key in
            if c.equals(key, "surface") { guard seen & 1 == 0, let v = c.scanUInt64() else { return false }; seen |= 1; surface = v; return true }
            if c.equals(key, "title") { guard seen & 2 == 0 else { return false }; seen |= 2; return decodeOptionalString(&c, into: &title) }
            if c.equals(key, "text") { guard seen & 4 == 0 else { return false }; seen |= 4; return decodeOptionalString(&c, into: &text) }
            if c.equals(key, "activity") { guard seen & 8 == 0 else { return false }; seen |= 8; return decodeOptionalString(&c, into: &activity) }
            return c.skipValue(depth: 1)
        }
        guard ok, let surface else { return nil }
        return .titleChanged(surface: SurfaceID(rawValue: surface), title: text ?? title ?? "",
                             activity: activity.flatMap(TerminalTitle.Activity.init(rawValue:)))
    }

    private static func decodeScrollChanged(_ cursor: inout DaemonJSONCursor) -> DaemonEvent? {
        var surface: UInt64?; var offset: UInt64?; var atBottom: Bool?; var seen: UInt8 = 0
        let ok = scanObject(&cursor) { c, key in
            if c.equals(key, "surface") { guard seen & 1 == 0, let v = c.scanUInt64() else { return false }; seen |= 1; surface = v; return true }
            if c.equals(key, "offset") { guard seen & 2 == 0, let v = c.scanUInt64() else { return false }; seen |= 2; offset = v; return true }
            if c.equals(key, "at_bottom") { guard seen & 4 == 0, let v = c.scanBool() else { return false }; seen |= 4; atBottom = v; return true }
            return c.skipValue(depth: 1)
        }
        guard ok, let surface, let offset, let atBottom else { return nil }
        return .scrollChanged(surface: SurfaceID(rawValue: surface), offset: offset, atBottom: atBottom)
    }

    private static func decodeSurfaceResized(_ cursor: inout DaemonJSONCursor) -> DaemonEvent? {
        var surface: UInt64?; var cols: Int?; var rows: Int?; var seen: UInt8 = 0
        let ok = scanObject(&cursor) { c, key in
            if c.equals(key, "surface") { guard seen & 1 == 0, let v = c.scanUInt64() else { return false }; seen |= 1; surface = v; return true }
            if c.equals(key, "cols") { guard seen & 2 == 0, let v = c.scanInt() else { return false }; seen |= 2; cols = v; return true }
            if c.equals(key, "rows") { guard seen & 4 == 0, let v = c.scanInt() else { return false }; seen |= 4; rows = v; return true }
            return c.skipValue(depth: 1)
        }
        guard ok, let surface, let cols, let rows else { return nil }
        return .surfaceResized(surface: SurfaceID(rawValue: surface), size: CellSize(cols: cols, rows: rows))
    }

    private static func decodeSingleUInt64(_ cursor: inout DaemonJSONCursor, key target: StaticString) -> UInt64? {
        var found: UInt64?; var seen = false
        let ok = scanObject(&cursor) { c, key in
            if c.equals(key, target) { guard !seen, let v = c.scanUInt64() else { return false }; seen = true; found = v; return true }
            return c.skipValue(depth: 1)
        }
        return ok ? found : nil
    }

    private static func decodeSingleString(_ cursor: inout DaemonJSONCursor, key target: StaticString) -> String? {
        var found: String?; var seen = false
        let ok = scanObject(&cursor) { c, key in
            if c.equals(key, target) { guard !seen, let v = c.decodeString() else { return false }; seen = true; found = v; return true }
            return c.skipValue(depth: 1)
        }
        return ok ? found : nil
    }

    private static func decodeTreeChanged(_ cursor: inout DaemonJSONCursor) -> DaemonEvent? {
        var transaction: ClientTransactionID?; var seen = false
        let ok = scanObject(&cursor) { c, key in
            if c.equals(key, "transaction") {
                guard !seen else { return false }
                seen = true
                if c.current == UInt8(ascii: "n") { return c.consumeNull() }
                if c.current == DaemonJSONCursor.quote {
                    guard let decoded = c.decodeString() else { return false }
                    transaction = ClientTransactionID(rawValue: decoded); return true
                }
                if let number = c.scanUInt64() { transaction = ClientTransactionID(rawValue: String(number)); return true }
                return false
            }
            return c.skipValue(depth: 1)
        }
        return ok ? .treeChanged(transaction: transaction) : nil
    }

    private static func decodeBookmarksChanged(_ cursor: inout DaemonJSONCursor) -> DaemonEvent? {
        var profileID: String?; var revision: UInt64?; var seen: UInt8 = 0
        let ok = scanObject(&cursor) { c, key in
            if c.equals(key, "browser_profile_id") { guard seen & 1 == 0, let v = c.decodeString() else { return false }; seen |= 1; profileID = v; return true }
            if c.equals(key, "bookmarks_revision") { guard seen & 2 == 0 else { return false }; seen |= 2; return decodeOptionalUInt64(&c, into: &revision) }
            return c.skipValue(depth: 1)
        }
        guard ok, let profileID else { return nil }
        return .bookmarksChanged(browserProfileID: profileID, revision: revision ?? 0)
    }

    private static func decodeHistoryChanged(_ cursor: inout DaemonJSONCursor) -> DaemonEvent? {
        var revision: UInt64?; var kinds: [String]?; var seen: UInt8 = 0
        let ok = scanObject(&cursor) { c, key in
            if c.equals(key, "revision") { guard seen & 1 == 0, let v = c.scanUInt64() else { return false }; seen |= 1; revision = v; return true }
            if c.equals(key, "kinds") {
                guard seen & 2 == 0 else { return false }
                seen |= 2
                if c.current == UInt8(ascii: "n") { return c.consumeNull() }
                guard let parsed = decodeStringArray(&c) else { return false }
                kinds = parsed; return true
            }
            return c.skipValue(depth: 1)
        }
        guard ok, let revision else { return nil }
        return .historyChanged(revision: revision, kinds: kinds ?? [])
    }

    private static func decodeStringArray(_ cursor: inout DaemonJSONCursor) -> [String]? {
        guard cursor.current == DaemonJSONCursor.openBracket else { return nil }
        cursor.index += 1; cursor.skipSpace()
        var items: [String] = []
        if cursor.current == DaemonJSONCursor.closeBracket { cursor.index += 1; return items }
        while cursor.index < cursor.count {
            cursor.skipSpace()
            guard let item = cursor.decodeString() else { return nil }
            items.append(item)
            cursor.skipSpace()
            let sep = cursor.current
            if sep == DaemonJSONCursor.comma { cursor.index += 1; continue }
            if sep == DaemonJSONCursor.closeBracket { cursor.index += 1; return items }
            return nil
        }
        return nil
    }

    private static func decodeOverflow(_ cursor: inout DaemonJSONCursor) -> DaemonEvent? {
        var error: String?; var seen = false
        let ok = scanObject(&cursor) { c, key in
            if c.equals(key, "error") { guard !seen else { return false }; seen = true; return decodeOptionalString(&c, into: &error) }
            return c.skipValue(depth: 1)
        }
        return ok ? .overflow(error ?? "overflow") : nil
    }

    private static func decodeScreenDeviceChanged(_ cursor: inout DaemonJSONCursor) -> DaemonEvent? {
        var seen = false; var rawID: String?
        let ok = scanObject(&cursor) { c, key in
            if c.equals(key, "screen_device_id") { guard !seen else { return false }; seen = true; return decodeOptionalString(&c, into: &rawID) }
            return c.skipValue(depth: 1)
        }
        guard ok, seen else { return nil }
        let normalized = DaemonIdentity.normalizedScreenDeviceID(rawID)
        if rawID != nil && normalized == nil { return nil }
        return .screenDeviceChanged(normalized)
    }

    private static func decodeAgentPresenceChanged(_ cursor: inout DaemonJSONCursor) -> DaemonEvent? {
        var surface: UInt64?; var activityRaw: String?; var agent: String?; var session: String?
        var tool: String?; var path: String?; var line: UInt64?; var updatedAtMs: UInt64?; var seen: UInt16 = 0
        let ok = scanObject(&cursor) { c, key in
            if c.equals(key, "surface") { guard seen & 1 == 0, let v = c.scanUInt64() else { return false }; seen |= 1; surface = v; return true }
            if c.equals(key, "activity") { guard seen & 2 == 0 else { return false }; seen |= 2; return decodeOptionalString(&c, into: &activityRaw) }
            if c.equals(key, "agent") { guard seen & 4 == 0 else { return false }; seen |= 4; return decodeOptionalString(&c, into: &agent) }
            if c.equals(key, "session") { guard seen & 8 == 0 else { return false }; seen |= 8; return decodeOptionalString(&c, into: &session) }
            if c.equals(key, "tool") { guard seen & 16 == 0 else { return false }; seen |= 16; return decodeOptionalString(&c, into: &tool) }
            if c.equals(key, "path") { guard seen & 32 == 0 else { return false }; seen |= 32; return decodeOptionalString(&c, into: &path) }
            if c.equals(key, "line") { guard seen & 64 == 0 else { return false }; seen |= 64; return decodeOptionalUInt64(&c, into: &line) }
            if c.equals(key, "updated_at_ms") { guard seen & 128 == 0 else { return false }; seen |= 128; return decodeOptionalUInt64(&c, into: &updatedAtMs) }
            return c.skipValue(depth: 1)
        }
        guard ok, let surface else { return nil }
        let activity = activityRaw.map { AgentPresence.Activity(rawValue: $0) ?? .thinking }
        return .agentPresenceChanged(AgentPresence(surface: SurfaceID(rawValue: surface), activity: activity,
                                                   agent: agent, session: session, tool: tool, path: path,
                                                   line: line, updatedAtMs: updatedAtMs))
    }
}
