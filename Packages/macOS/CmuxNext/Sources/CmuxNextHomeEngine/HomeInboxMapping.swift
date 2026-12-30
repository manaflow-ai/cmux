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
        var packedKeys: [(key: UInt64, index: Int)] = []
        packedKeys.reserveCapacity(totalCount)
        var allPacked = true

        for list in lists {
            for row in list {
                if row.pinned {
                    pinnedRows.append(row)
                } else {
                    let idx = restRows.count
                    restRows.append(row)
                    if allPacked {
                        if let packed = packUTCKey(row.activityAt) {
                            packedKeys.append((packed, idx))
                        } else {
                            allPacked = false
                        }
                    }
                }
            }
        }
        if pinnedRows.count > 1 {
            pinnedRows.sort { ($0.pinPosition ?? .max, $0.id) < ($1.pinPosition ?? .max, $1.id) }
        }
        var result: [HomeInboxRequest.Row] = []
        result.reserveCapacity(pinnedRows.count + restRows.count)
        result.append(contentsOf: pinnedRows)
        if restRows.count <= 1 {
            result.append(contentsOf: restRows)
            return result
        }
        if allPacked {
            packedKeys.sort { lhs, rhs in
                lhs.key != rhs.key ? lhs.key > rhs.key : restRows[lhs.index].id < restRows[rhs.index].id
            }
            for entry in packedKeys {
                result.append(restRows[entry.index])
            }
        } else {
            var stringKeys: [(key: String, index: Int)] = []
            stringKeys.reserveCapacity(restRows.count)
            for idx in restRows.indices {
                stringKeys.append((timeKey(restRows[idx].activityAt), idx))
            }
            stringKeys.sort { lhs, rhs in
                lhs.key != rhs.key ? lhs.key > rhs.key : restRows[lhs.index].id < restRows[rhs.index].id
            }
            for entry in stringKeys {
                result.append(restRows[entry.index])
            }
        }
        return result
    }

    /// Packs a standard RFC 3339 UTC timestamp (`YYYY-MM-DDTHH:MM:SS(.frac)?Z?`) into an order-preserving
    /// `UInt64` whose numeric order is identical to lexicographic `timeKey(_:)` order. Returns `nil` for
    /// non-standard strings so `ordered(_:)` falls back to full `timeKey(_:)` sorting.
    @inline(__always)
    private static func packUTCKey(_ time: String) -> UInt64? {
        var copy = time
        return copy.withUTF8 { buf in
            var end = buf.count
            if end > 0, buf[end - 1] == 0x5A { end -= 1 }  // trailing 'Z'
            guard end >= 19,
                  buf[4] == 0x2D, buf[7] == 0x2D, buf[10] == 0x54, buf[13] == 0x3A, buf[16] == 0x3A else {
                return nil
            }
            @inline(__always)
            func digit(_ idx: Int) -> UInt64? {
                let b = buf[idx]
                guard b >= 0x30, b <= 0x39 else { return nil }
                return UInt64(b - 0x30)
            }
            guard let y0 = digit(0), let y1 = digit(1), let y2 = digit(2), let y3 = digit(3),
                  let m0 = digit(5), let m1 = digit(6),
                  let d0 = digit(8), let d1 = digit(9),
                  let h0 = digit(11), let h1 = digit(12),
                  let n0 = digit(14), let n1 = digit(15),
                  let s0 = digit(17), let s1 = digit(18) else { return nil }
            let f0: UInt64
            let f1: UInt64
            let f2: UInt64
            if end == 19 {
                (f0, f1, f2) = (0, 0, 0)
            } else {
                guard buf[19] == 0x2E else { return nil }
                if end > 20, buf[20] == 0x2E { return nil }
                if end > 20 {
                    guard let d = digit(20) else { return nil }
                    f0 = d
                } else { f0 = 0 }
                if end > 21 {
                    guard let d = digit(21) else { return nil }
                    f1 = d
                } else { f1 = 0 }
                if end > 22 {
                    guard let d = digit(22) else { return nil }
                    f2 = d
                } else { f2 = 0 }
            }
            let year = y0 * 1000 + y1 * 100 + y2 * 10 + y3
            let month = m0 * 10 + m1
            let day = d0 * 10 + d1
            let hour = h0 * 10 + h1
            let minute = n0 * 10 + n1
            let second = s0 * 10 + s1
            let millis = f0 * 100 + f1 * 10 + f2
            // Bit-pack preserving exact lexicographical order: year(14)|month(7)|day(7)|hour(7)|min(7)|sec(7)|ms(10) = 59 bits
            return (year << 45) | (month << 38) | (day << 31) | (hour << 24) | (minute << 17) | (second << 10) | millis
        }
    }

    /// An RFC 3339 UTC time with its fraction as exactly three digits, so two owners' times sort as text
    /// (the daemon's merge key: `...:07Z` is `...:07.000`).
    static func timeKey(_ time: String) -> String {
        var copy = time
        let fast: String? = copy.withUTF8 { buf in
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
            let outLen = baseEnd + 4
            return String(unsafeUninitializedCapacity: outLen) { out in
                for i in 0..<baseEnd { out[i] = buf[i] }
                out[baseEnd] = 0x2E
                out[baseEnd + 1] = f0
                out[baseEnd + 2] = f1
                out[baseEnd + 3] = f2
                return outLen
            }
        }
        if let fast { return fast }
        let plain = time.hasSuffix("Z") ? String(time.dropLast()) : time
        let parts = plain.split(separator: ".", maxSplits: 1)
        let fraction = parts.count > 1 ? String(parts[1].prefix(3)) : ""
        return String(parts.first ?? "") + "." + fraction.padding(toLength: 3, withPad: "0", startingAt: 0)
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
