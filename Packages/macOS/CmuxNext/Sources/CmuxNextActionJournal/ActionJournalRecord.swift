import Foundation

/// High-level action kind recorded in the user & agent action journal.
public enum ActionJournalKind: String, Codable, Equatable, Sendable {
    case open
    case close
    case rename
    case move
    case focus
    case split
    case pin
    case unpin
    case command
    case click
    case typing
    case reopen
}

/// High-level actor category recorded in the action journal.
public enum ActionJournalActorKind: String, Codable, Equatable, Sendable {
    case user
    case agent
    case cli
    case mcp
    case script
    case remote
    case page
    case app
    case daemon
}

/// One action journal entry (shared JSONL schema with `cmux-tui-core::action_journal::ActionRecord`).
public struct ActionJournalRecord: Codable, Equatable, Sendable {
    public var seq: UInt64
    public var atMs: UInt64
    public var at: String
    public var kind: String
    public var targetKind: String
    public var actionID: String
    public var actor: String
    public var actorKind: String
    public var source: String?
    public var entrypoint: String?
    public var workspaceID: String?
    public var workspaceKey: String?
    public var tabID: String?
    public var paneID: String?
    public var windowID: String?
    public var surfaceID: String?
    public var surfaceKind: String?
    public var title: String?
    public var detail: String?

    enum CodingKeys: String, CodingKey {
        case seq
        case atMs = "at_ms"
        case at
        case kind
        case targetKind = "target_kind"
        case actionID = "action_id"
        case actor
        case actorKind = "actor_kind"
        case source
        case entrypoint
        case workspaceID = "workspace_id"
        case workspaceKey = "workspace_key"
        case tabID = "tab_id"
        case paneID = "pane_id"
        case windowID = "window_id"
        case surfaceID = "surface_id"
        case surfaceKind = "surface_kind"
        case title
        case detail
    }

    public init(
        seq: UInt64 = 0,
        atMs: UInt64 = 0,
        at: String = "",
        kind: ActionJournalKind,
        targetKind: String,
        actionID: String,
        actor: String,
        actorKind: ActionJournalActorKind,
        source: String? = "app",
        entrypoint: String? = nil,
        workspaceID: String? = nil,
        workspaceKey: String? = nil,
        tabID: String? = nil,
        paneID: String? = nil,
        windowID: String? = nil,
        surfaceID: String? = nil,
        surfaceKind: String? = nil,
        title: String? = nil,
        detail: String? = nil
    ) {
        self.seq = seq
        self.atMs = atMs
        self.at = at
        self.kind = kind.rawValue
        self.targetKind = targetKind
        self.actionID = actionID
        self.actor = actor
        self.actorKind = actorKind.rawValue
        self.source = source
        self.entrypoint = entrypoint
        self.workspaceID = workspaceID
        self.workspaceKey = workspaceKey
        self.tabID = tabID
        self.paneID = paneID
        self.windowID = windowID
        self.surfaceID = surfaceID
        self.surfaceKind = surfaceKind
        if kind == .typing {
            self.title = nil
            self.detail = nil
        } else {
            self.title = title
            self.detail = detail
        }
    }

    /// Enforces the privacy invariant: typing events never retain text, titles, or details.
    public func sanitized() -> ActionJournalRecord {
        guard kind == ActionJournalKind.typing.rawValue else { return self }
        var copy = self
        copy.title = nil
        copy.detail = nil
        return copy
    }

    public var isUser: Bool {
        actorKind == ActionJournalActorKind.user.rawValue
    }
}

/// Filter parameters for querying the action journal.
public struct ActionJournalQuery: Equatable, Sendable {
    public var sinceMs: UInt64?
    public var kind: String?
    public var actor: String?
    public var targetKind: String?
    public var workspaceID: String?
    public var workspaceKey: String?
    public var tabID: String?
    public var limit: Int

    public init(
        sinceMs: UInt64? = nil,
        kind: String? = nil,
        actor: String? = nil,
        targetKind: String? = nil,
        workspaceID: String? = nil,
        workspaceKey: String? = nil,
        tabID: String? = nil,
        limit: Int = 200
    ) {
        self.sinceMs = sinceMs
        self.kind = kind
        self.actor = actor
        self.targetKind = targetKind
        self.workspaceID = workspaceID
        self.workspaceKey = workspaceKey
        self.tabID = tabID
        self.limit = min(5000, max(1, limit))
    }

    public func matches(_ record: ActionJournalRecord) -> Bool {
        if let sinceMs, record.atMs < sinceMs { return false }
        if let kind, record.kind.caseInsensitiveCompare(kind) != .orderedSame { return false }
        if let actor {
            let lower = actor.lowercased()
            let kindMatches = record.actorKind.lowercased() == lower
            let nameLower = record.actor.lowercased()
            let nameMatches = nameLower == lower || nameLower.hasPrefix("\(lower):")
            if !kindMatches && !nameMatches { return false }
        }
        if let targetKind, record.targetKind.caseInsensitiveCompare(targetKind) != .orderedSame {
            return false
        }
        if let workspaceID, record.workspaceID != workspaceID { return false }
        if let workspaceKey, record.workspaceKey != workspaceKey { return false }
        if let tabID, record.tabID != tabID { return false }
        return true
    }
}

/// Result returned by `ActionJournal.flushAndQuery(_:)` and `action_history.list`.
public struct ActionJournalReport: Codable, Equatable, Sendable {
    public var dir: String?
    public var diskBytes: UInt64
    public var dropped: UInt64
    public var total: Int
    public var entries: [ActionJournalRecord]

    enum CodingKeys: String, CodingKey {
        case dir
        case diskBytes = "disk_bytes"
        case dropped
        case total
        case entries
    }

    public init(
        dir: String?,
        diskBytes: UInt64,
        dropped: UInt64,
        total: Int,
        entries: [ActionJournalRecord]
    ) {
        self.dir = dir
        self.diskBytes = diskBytes
        self.dropped = dropped
        self.total = total
        self.entries = entries
    }
}

/// Parses a relative duration (`90s`, `15m`, `1h`, `2d`, or bare seconds) into seconds.
public func parseActionJournalSinceSeconds(_ text: String) -> Double? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let last = trimmed.last else { return nil }
    let units: [Character: Double] = [
        "s": 1, "S": 1,
        "m": 60, "M": 60,
        "h": 3600, "H": 3600,
        "d": 86400, "D": 86400,
    ]
    if let multiplier = units[last], let value = Double(trimmed.dropLast()), value >= 0 {
        return value * multiplier
    }
    if let value = Double(trimmed), value >= 0 {
        return value
    }
    return nil
}

/// Formats unix epoch milliseconds as ISO-8601 UTC (`YYYY-MM-DDTHH:MM:SS.mmmZ`)
/// using pure integer math and a fixed 24-byte ASCII buffer (zero Foundation printf).
public func formatActionJournalUTC(_ unixMs: UInt64) -> String {
    let totalSeconds = unixMs / 1000
    let millis = Int(unixMs % 1000)
    let days = Int64(totalSeconds / 86_400)
    let secOfDay = totalSeconds % 86_400
    let hour = Int(secOfDay / 3600)
    let minute = Int((secOfDay % 3600) / 60)
    let second = Int(secOfDay % 60)
    let z = days + 719_468
    let era = (z >= 0 ? z : z - 146_096) / 146_097
    let doe = UInt64(z - era * 146_097)
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
    let y = Int64(yoe) + era * 400
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    let mp = (5 * doy + 2) / 153
    let day = Int(doy - (153 * mp + 2) / 5 + 1)
    let month = Int(mp < 10 ? mp + 3 : mp - 9)
    let year = Int(max(0, min(9999, month <= 2 ? y + 1 : y)))

    @inline(__always) func digit(_ v: Int) -> UInt8 { UInt8(48 + (v % 10)) }
    let bytes: [UInt8] = [
        digit(year / 1000), digit(year / 100), digit(year / 10), digit(year),
        0x2D, // '-'
        digit(month / 10), digit(month),
        0x2D, // '-'
        digit(day / 10), digit(day),
        0x54, // 'T'
        digit(hour / 10), digit(hour),
        0x3A, // ':'
        digit(minute / 10), digit(minute),
        0x3A, // ':'
        digit(second / 10), digit(second),
        0x2E, // '.'
        digit(millis / 100), digit(millis / 10), digit(millis),
        0x5A, // 'Z'
    ]
    return String(decoding: bytes, as: UTF8.self)
}
