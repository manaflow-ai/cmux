import CmuxHomeCore
import CmuxNextDaemon
import CmuxNextHomeModel
import Foundation

/// The owner's `home-inbox` rows as the Messages list's rows, field for field: each owned row is the
/// store's row (its people and preview) with the owner's kind, name, unread, pin and mark, in the
/// owner's order. Conversations the owner does not list (Cloud ones, until `home-inbox` has them) keep
/// this Mac's pins and marks: their pins go among the owner's by the position a drag gave them
/// (``HomePins/positions``; never dragged: after the owner's), the others go among the owner's
/// unpinned rows by their time.
struct HomeInboxMapping {
    private(set) var rows: [InboxRow] = []
    private(set) var pinned: Set<ConversationID> = []
    private(set) var unreadMarks: Set<ConversationID> = []

    init(owned: [HomeInboxRequest.Row], listed: [InboxRow], pins: HomePins, unreadMarks marks: Set<ConversationID>) {
        var byID: [ConversationID: InboxRow] = [:]
        byID.reserveCapacity(listed.count)
        for row in listed where byID[row.id] == nil {
            byID[row.id] = row
        }
        var ownedIDs = Set<ConversationID>(minimumCapacity: owned.count)
        var ownedPinned: [(row: InboxRow, position: UInt64?)] = []
        var ownedRest: [InboxRow] = []
        ownedRest.reserveCapacity(owned.count)
        for row in owned {
            let id = ConversationID(row.id)
            ownedIDs.insert(id)
            guard var mapped = byID[id] else { continue }
            mapped.kind = Self.kind(row.kind)
            // The owner's name wins only when it is a name: an untitled DM row carries no name
            // (or, from an older daemon, its peer's raw id), and then the people's names stay.
            if !row.name.isEmpty, !row.name.isHomeInternalID { mapped.title = row.name }
            // A row the store knows only from the cache (no newest message yet) shows the owner's
            // preview, never an empty line under its name.
            if mapped.summary.lastMessage == nil, mapped.preview.isEmpty, let preview = row.preview, !preview.isEmpty {
                mapped.preview = preview
            }
            mapped.unread = row.unread
            mapped.isPinned = row.pinned
            mapped.summary.muted = row.muted ?? mapped.summary.muted
            if row.markedUnread { unreadMarks.insert(mapped.id) }
            if row.pinned {
                pinned.insert(mapped.id)
                ownedPinned.append((mapped, row.pinPosition))
            } else {
                ownedRest.append(mapped)
            }
        }
        var others: [InboxRow] = []
        if listed.count > ownedIDs.count {
            others.reserveCapacity(listed.count - ownedIDs.count)
        }
        for row in listed where !ownedIDs.contains(row.id) {
            others.append(row)
            if marks.contains(row.id) { unreadMarks.insert(row.id) }
        }
        let (otherPinned, otherRest) = pins.split(others)
        for row in otherPinned { pinned.insert(row.id) }
        let totalPinned = ownedPinned.count + otherPinned.count
        var combinedPinned: [(row: InboxRow, position: UInt64, offset: Int)] = []
        combinedPinned.reserveCapacity(totalPinned)
        for (offset, entry) in ownedPinned.enumerated() {
            combinedPinned.append((entry.row, entry.position ?? .max, offset))
        }
        for (idx, row) in otherPinned.enumerated() {
            combinedPinned.append((row, pins.position(of: row.id) ?? .max, ownedPinned.count + idx))
        }
        if combinedPinned.count > 1 {
            combinedPinned.sort { ($0.position, $0.offset) < ($1.position, $1.offset) }
        }
        let rest = Self.merged(ownedRest, otherRest)
        rows.reserveCapacity(combinedPinned.count + rest.count)
        for entry in combinedPinned { rows.append(entry.row) }
        rows.append(contentsOf: rest)
    }

    /// The rows of several owners as one list: with one owner its own order; else pinned rows by pin
    /// position (each owner numbers its pins by time; none last), then the others newest first (spec `home-inbox`).
    static func ordered(_ lists: [[HomeInboxRequest.Row]]) -> [HomeInboxRequest.Row] {
        var nonEmptyCount = 0
        var singleIndex = -1
        var totalCount = 0
        for index in lists.indices where !lists[index].isEmpty {
            nonEmptyCount += 1
            singleIndex = index
            totalCount += lists[index].count
        }
        if nonEmptyCount == 0 { return [] }
        if nonEmptyCount == 1 { return lists[singleIndex] }
        var pinnedRows: [HomeInboxRequest.Row] = []
        var restRows: [HomeInboxRequest.Row] = []
        restRows.reserveCapacity(totalCount)
        for list in lists {
            for row in list {
                if row.pinned {
                    pinnedRows.append(row)
                } else {
                    restRows.append(row)
                }
            }
        }
        if pinnedRows.count > 1 {
            pinnedRows.sort { ($0.pinPosition ?? .max, $0.id) < ($1.pinPosition ?? .max, $1.id) }
        }
        if restRows.count > 1 {
            restRows.sort { lhs, rhs in
                let cmp = compareTimeKeys(lhs.activityAt, rhs.activityAt)
                return cmp != 0 ? cmp > 0 : lhs.id < rhs.id
            }
        }
        if pinnedRows.isEmpty { return restRows }
        var result: [HomeInboxRequest.Row] = []
        result.reserveCapacity(pinnedRows.count + restRows.count)
        result.append(contentsOf: pinnedRows)
        result.append(contentsOf: restRows)
        return result
    }

    /// An RFC 3339 UTC time with its fraction as exactly three digits, so two owners' times sort as text
    /// (the daemon's merge key: `...:07Z` is `...:07.000`).
    static func timeKey(_ time: String) -> String {
        var copy = time
        let fast: String? = copy.withUTF8 { buf in
            guard let parsed = parseFastASCIIKey(buf) else { return nil }
            let outLen = parsed.baseEnd + 4
            return String(unsafeUninitializedCapacity: outLen) { out in
                for i in 0..<parsed.baseEnd { out[i] = buf[i] }
                out[parsed.baseEnd] = 0x2E  // '.'
                out[parsed.baseEnd + 1] = parsed.f0
                out[parsed.baseEnd + 2] = parsed.f1
                out[parsed.baseEnd + 3] = parsed.f2
                return outLen
            }
        }
        if let fast { return fast }
        return slowTimeKey(time)
    }

    private static func slowTimeKey(_ time: String) -> String {
        let plain = time.hasSuffix("Z") ? String(time.dropLast()) : time
        let parts = plain.split(separator: ".", maxSplits: 1)
        let fraction = parts.count > 1 ? String(parts[1].prefix(3)) : ""
        return String(parts.first ?? "") + "." + fraction.padding(toLength: 3, withPad: "0", startingAt: 0)
    }

    private struct FastASCIIKey {
        let baseEnd: Int
        let f0: UInt8
        let f1: UInt8
        let f2: UInt8
    }

    /// Extracts `(baseEnd, f0, f1, f2)` for any ASCII string without leading `.` or `..`, matching
    /// `slowTimeKey` byte-for-byte with zero heap allocations.
    @inline(__always)
    private static func parseFastASCIIKey(_ buf: UnsafeBufferPointer<UInt8>) -> FastASCIIKey? {
        var end = buf.count
        if end > 0, buf[end - 1] == 0x5A { end -= 1 }  // trailing 'Z'
        var dot = -1
        for i in 0..<end {
            let b = buf[i]
            if b >= 0x80 { return nil }
            if b == 0x2E, dot < 0 { dot = i }
        }
        if dot == 0 { return nil }
        if dot > 0, dot + 1 < end, buf[dot + 1] == 0x2E { return nil }
        let baseEnd = dot >= 0 ? dot : end
        let f0: UInt8 = (dot >= 0 && dot + 1 < end) ? buf[dot + 1] : 0x30
        let f1: UInt8 = (dot >= 0 && dot + 2 < end) ? buf[dot + 2] : 0x30
        let f2: UInt8 = (dot >= 0 && dot + 3 < end) ? buf[dot + 3] : 0x30
        return FastASCIIKey(baseEnd: baseEnd, f0: f0, f1: f1, f2: f2)
    }

    /// Compares `timeKey(lhs)` and `timeKey(rhs)` lexicographically without allocating Strings.
    private static func compareTimeKeys(_ lhs: String, _ rhs: String) -> Int {
        var lCopy = lhs
        var rCopy = rhs
        let fast: Int? = lCopy.withUTF8 { lb in
            guard let lk = parseFastASCIIKey(lb) else { return nil }
            return rCopy.withUTF8 { rb in
                guard let rk = parseFastASCIIKey(rb) else { return nil }
                if lk.baseEnd == rk.baseEnd {
                    for i in 0..<lk.baseEnd {
                        let a = lb[i], b = rb[i]
                        if a != b { return a < b ? -1 : 1 }
                    }
                    if lk.f0 != rk.f0 { return lk.f0 < rk.f0 ? -1 : 1 }
                    if lk.f1 != rk.f1 { return lk.f1 < rk.f1 ? -1 : 1 }
                    if lk.f2 != rk.f2 { return lk.f2 < rk.f2 ? -1 : 1 }
                    return 0
                }
                let lLen = lk.baseEnd + 4
                let rLen = rk.baseEnd + 4
                let shared = min(lLen, rLen)
                @inline(__always)
                func byteAt(_ buf: UnsafeBufferPointer<UInt8>, _ key: FastASCIIKey, _ index: Int) -> UInt8 {
                    if index < key.baseEnd { return buf[index] }
                    switch index - key.baseEnd {
                    case 0: return 0x2E
                    case 1: return key.f0
                    case 2: return key.f1
                    default: return key.f2
                    }
                }
                for i in 0..<shared {
                    let a = byteAt(lb, lk, i), b = byteAt(rb, rk, i)
                    if a != b { return a < b ? -1 : 1 }
                }
                return lLen == rLen ? 0 : (lLen < rLen ? -1 : 1)
            }
        }
        if let fast { return fast }
        let lKey = slowTimeKey(lhs), rKey = slowTimeKey(rhs)
        return lKey == rKey ? 0 : (lKey < rKey ? -1 : 1)
    }

    /// The owner's kinds; a channel draws as a group (the list has no channel style of its own).
    static func kind(_ kind: String) -> CmuxHomeCore.ConversationSummary.Kind {
        switch kind {
        case "chief": .chief
        case "direct": .direct
        default: .group
        }
    }

    /// Two lists, each newest first, as one: the owner's order kept, another row before an owned row
    /// only when it is newer.
    static func merged(_ owned: [InboxRow], _ others: [InboxRow]) -> [InboxRow] {
        guard !others.isEmpty else { return owned }
        var result: [InboxRow] = []
        result.reserveCapacity(owned.count + others.count)
        var o = owned.startIndex, c = others.startIndex
        while o < owned.endIndex || c < others.endIndex {
            if c < others.endIndex, o == owned.endIndex || others[c].timestamp > owned[o].timestamp {
                result.append(others[c])
                c += 1
            } else {
                result.append(owned[o])
                o += 1
            }
        }
        return result
    }
}
