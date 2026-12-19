import CmuxNextDesign
import CoreGraphics
import Foundation

/// The layout's rows as bytes, as `cmux_layout_reducer::sidebar_layout_bytes` reads and writes them (the format is
/// written out at the top of that file): the list hands its rows to the layout handle once (``SidebarLayoutHandle``)
/// and reads back only the rows a splice made, and neither side runs a JSON coder over a row. One `JSONEncoder` pass
/// per row of the section, on every insert and close, was 13% of a 1,484-workspace session's main-thread stalls.
///
/// Little endian, unaligned. A string is a `UInt32` byte count and its UTF-8.
nonisolated enum SidebarLayoutBytes {
    /// The byte form's version (`VERSION`).
    static let version = 1

    /// A layout's flags.
    static let hasGap: UInt8 = 1, hasPinnedChats: UInt8 = 1 << 1, hasEarlierChats: UInt8 = 1 << 2

    /// A row's first flags.
    static let sectionSame: UInt8 = 1, hasGroup: UInt8 = 1 << 1, groupSame: UInt8 = 1 << 2, hasParent: UInt8 = 1 << 3
    static let lastInGroup: UInt8 = 1 << 4, collapsed: UInt8 = 1 << 5, titlesProjects: UInt8 = 1 << 6, standsForGroup: UInt8 = 1 << 7

    /// A row's second flags.
    static let hasColor: UInt8 = 1, hasContent: UInt8 = 1 << 1, hasTreeFold: UInt8 = 1 << 2, treeFoldCollapsed: UInt8 = 1 << 3
    static let hasRollUp: UInt8 = 1 << 4

    /// `SidebarStatusSection` in Rust's order (`STATUS`).
    static let statuses: [SidebarStatusSection] = [.needsYou, .done, .failed, .ciFailing, .working, .idle]

    /// `SidebarDoneFoldID.Kind` by Rust's tag (`FOLD_KINDS`); 2 is a kind this app does not draw.
    static let foldKinds: [SidebarDoneFoldID.Kind?] = [.done, .settled, nil, .archived, .projects]

    /// Writes the byte form.
    struct Writer {
        private(set) var bytes: [UInt8] = []

        init(capacity: Int = 0) { bytes.reserveCapacity(capacity) }

        mutating func u8(_ value: UInt8) { bytes.append(value) }

        mutating func u32(_ value: Int) {
            withUnsafeBytes(of: UInt32(clamping: value).littleEndian) { bytes.append(contentsOf: $0) }
        }

        mutating func f64(_ value: CGFloat) {
            withUnsafeBytes(of: Double(value).bitPattern.littleEndian) { bytes.append(contentsOf: $0) }
        }

        mutating func string(_ value: String) {
            var value = value
            value.withUTF8 { utf8 in
                u32(utf8.count)
                bytes.append(contentsOf: utf8)
            }
        }

        mutating func optionalString(_ value: String?) {
            guard let value else { return u8(0) }
            u8(1)
            string(value)
        }

        mutating func section(_ id: SectionID) {
            switch id {
            case .pinned: u8(0)
            case let .machine(machine):
                u8(1)
                string(machine.rawValue)
            case let .custom(custom):
                u8(2)
                string(custom)
            }
        }

        mutating func fold(_ fold: SidebarDoneFoldID) {
            section(fold.section)
            optionalString(fold.group?.rawValue)
            u8(UInt8(clamping: SidebarLayoutBytes.foldKinds.firstIndex(of: fold.kind) ?? 0))
            optionalString(fold.folder)
        }

        mutating func key(_ key: SidebarRowKey) {
            switch key {
            case let .section(id):
                u8(0)
                section(id)
            case let .group(id):
                u8(1)
                string(id.rawValue)
            case let .workspace(id):
                u8(2)
                string(id.rawValue)
            case let .emptySection(id):
                u8(3)
                section(id)
            case let .emptyGroup(id):
                u8(4)
                string(id.rawValue)
            case let .folder(id, folder):
                u8(5)
                section(id)
                string(folder)
            case let .status(status):
                u8(6)
                u8(UInt8(clamping: SidebarLayoutBytes.statuses.firstIndex(of: status) ?? 0))
            case let .item(id):
                u8(7)
                string(id)
            case let .block(id):
                u8(8)
                string(id)
            case let .doneFold(id):
                u8(9)
                fold(id)
            case let .showMore(id):
                u8(10)
                fold(id)
            case let .listHeader(header):
                u8(11)
                switch header {
                case .projects: u8(0)
                case .recents: u8(1)
                case .addMachine: u8(2)
                }
            }
        }

        /// One row of a run; `previous` is the row before it in the run.
        mutating func row(_ row: SidebarRow, after previous: SidebarRow?) {
            let sectionSame = previous?.section == row.section
            let groupSame = row.group != nil && previous?.group == row.group
            var flags: UInt8 = 0
            if sectionSame { flags |= SidebarLayoutBytes.sectionSame }
            if row.group != nil { flags |= SidebarLayoutBytes.hasGroup }
            if groupSame { flags |= SidebarLayoutBytes.groupSame }
            if row.parentIndex != nil { flags |= SidebarLayoutBytes.hasParent }
            if row.isLastInGroup { flags |= SidebarLayoutBytes.lastInGroup }
            if row.isCollapsed { flags |= SidebarLayoutBytes.collapsed }
            if row.titlesProjects { flags |= SidebarLayoutBytes.titlesProjects }
            if row.standsForGroup { flags |= SidebarLayoutBytes.standsForGroup }
            let treeFold = row.content?.treeFold
            let rollUp = row.content?.rollUp
            var more: UInt8 = 0
            if row.groupColor != nil { more |= SidebarLayoutBytes.hasColor }
            if row.content != nil { more |= SidebarLayoutBytes.hasContent }
            if treeFold != nil { more |= SidebarLayoutBytes.hasTreeFold }
            if treeFold == .collapsed { more |= SidebarLayoutBytes.treeFoldCollapsed }
            if rollUp != nil { more |= SidebarLayoutBytes.hasRollUp }
            u8(flags)
            u8(more)
            key(row.key)
            f64(row.y)
            f64(row.height)
            if !sectionSame { section(row.section) }
            if let group = row.group, !groupSame { string(group.rawValue) }
            u32(row.siblingIndex)
            if let parent = row.parentIndex { u32(parent) }
            u32(row.childCount)
            u32(row.depth)
            if let color = row.groupColor { string(color.rawValue) }
            if let content = row.content { u32(content.treeDepth) }
            if let rollUp {
                u32(rollUp.blocked)
                u32(rollUp.failed)
                u32(rollUp.running)
                u32(rollUp.unread)
                u32(rollUp.total)
            }
        }

        /// A layout (a seed): its numbers and every row.
        mutating func layout(_ layout: SidebarLayout) {
            u32(SidebarLayoutBytes.version)
            u32(layout.rows.count)
            f64(layout.totalHeight)
            f64(layout.rowSpacing)
            var flags: UInt8 = 0
            if layout.gapY != nil { flags |= SidebarLayoutBytes.hasGap }
            if layout.pinnedChatsY != nil { flags |= SidebarLayoutBytes.hasPinnedChats }
            if layout.earlierChatsY != nil { flags |= SidebarLayoutBytes.hasEarlierChats }
            u8(flags)
            f64(layout.gapY ?? 0)
            f64(layout.gapHeight)
            f64(layout.gapShift)
            f64(layout.pinnedChatsY ?? 0)
            f64(layout.earlierChatsY ?? 0)
            var previous: SidebarRow?
            for row in layout.rows {
                self.row(row, after: previous)
                previous = row
            }
        }
    }

    /// Reads the byte form from the front; every read answers nil past the end.
    struct Reader {
        private let bytes: UnsafeRawBufferPointer
        private(set) var offset = 0

        init(_ bytes: UnsafeRawBufferPointer, at offset: Int = 0) {
            self.bytes = bytes
            self.offset = offset
        }

        var isAtEnd: Bool { offset == bytes.count }

        /// Whether `count` more bytes are there.
        private func has(_ count: Int) -> Bool { count >= 0 && offset >= 0 && count <= bytes.count - offset }

        /// Skips `count` bytes; false (nothing skipped) when they are not there.
        mutating func skip(_ count: Int) -> Bool {
            guard has(count) else { return false }
            offset += count
            return true
        }

        mutating func u8() -> UInt8? {
            guard has(1) else { return nil }
            defer { offset += 1 }
            return bytes.loadUnaligned(fromByteOffset: offset, as: UInt8.self)
        }

        mutating func u32() -> Int? {
            guard has(4) else { return nil }
            defer { offset += 4 }
            return Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
        }

        mutating func i32() -> Int? {
            guard has(4) else { return nil }
            defer { offset += 4 }
            return Int(Int32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int32.self)))
        }

        mutating func f64() -> CGFloat? {
            guard has(8) else { return nil }
            defer { offset += 8 }
            return CGFloat(Double(bitPattern: UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))))
        }

        mutating func string() -> String? {
            guard let count = u32(), has(count) else { return nil }
            defer { offset += count }
            return String(decoding: UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + count]), as: UTF8.self)
        }

        /// A string behind its presence byte: `.some(nil)` for none, nil for bytes that are not one.
        mutating func optionalString() -> String?? {
            switch u8() {
            case 0: return .some(nil)
            case 1: return string().map { .some($0) }
            default: return nil
            }
        }

        mutating func section() -> SectionID? {
            switch u8() {
            case 0: return .pinned
            case 1: return string().map { .machine(MachineID($0)) }
            case 2: return string().map { .custom($0) }
            default: return nil
            }
        }

        mutating func fold() -> SidebarDoneFoldID? {
            guard let section = self.section(), let group = optionalString(), let tag = u8(), Int(tag) < SidebarLayoutBytes.foldKinds.count,
                  let kind = SidebarLayoutBytes.foldKinds[Int(tag)], let folder = optionalString() else { return nil }
            return SidebarDoneFoldID(section: section, group: group.map(GroupID.init), kind: kind, folder: folder)
        }

        mutating func key() -> SidebarRowKey? {
            switch u8() {
            case 0: return section().map { .section($0) }
            case 1: return string().map { .group(GroupID($0)) }
            case 2: return string().map { .workspace(WorkspaceID($0)) }
            case 3: return section().map { .emptySection($0) }
            case 4: return string().map { .emptyGroup(GroupID($0)) }
            case 5:
                guard let section = self.section(), let folder = string() else { return nil }
                return .folder(section, folder)
            case 6:
                guard let tag = u8(), Int(tag) < SidebarLayoutBytes.statuses.count else { return nil }
                return .status(SidebarLayoutBytes.statuses[Int(tag)])
            case 7: return string().map { .item($0) }
            case 8: return string().map { .block($0) }
            case 9: return fold().map { .doneFold($0) }
            case 10: return fold().map { .showMore($0) }
            case 11:
                switch u8() {
                case 0: return .listHeader(.projects)
                case 1: return .listHeader(.recents)
                case 2: return .listHeader(.addMachine)
                default: return nil
                }
            default: return nil
            }
        }

        /// One row of a run; `previous` is the row before it in the run. A row that draws content takes `content` of
        /// its workspace (an empty one for any other row) with the tree's depth, chevron and roll-up the bytes carry,
        /// as `SidebarLayoutWire.Row.row` does.
        mutating func row(after previous: SidebarRow?, content shown: (WorkspaceID) -> WorkspaceRowContent?) -> SidebarRow? {
            guard let flags = u8(), let more = u8(), let key = self.key(), let y = f64(), let height = f64() else { return nil }
            func on(_ bit: UInt8) -> Bool { flags & bit != 0 }
            func also(_ bit: UInt8) -> Bool { more & bit != 0 }
            let section: SectionID
            if on(SidebarLayoutBytes.sectionSame) {
                guard let previous else { return nil }
                section = previous.section
            } else {
                guard let read = self.section() else { return nil }
                section = read
            }
            var group: GroupID?
            if on(SidebarLayoutBytes.hasGroup) {
                if on(SidebarLayoutBytes.groupSame) {
                    guard let same = previous?.group else { return nil }
                    group = same
                } else {
                    guard let read = string() else { return nil }
                    group = GroupID(read)
                }
            }
            guard let siblingIndex = u32() else { return nil }
            var parentIndex: Int?
            if on(SidebarLayoutBytes.hasParent) {
                guard let read = u32() else { return nil }
                parentIndex = read
            }
            guard let childCount = u32(), let depth = u32() else { return nil }
            var groupColor: GroupColor?
            if also(SidebarLayoutBytes.hasColor) {
                guard let name = string(), let color = GroupColor(rawValue: name) else { return nil }
                groupColor = color
            }
            var drawn: WorkspaceRowContent?
            if also(SidebarLayoutBytes.hasContent) {
                guard let treeDepth = u32() else { return nil }
                var rollUp: SidebarTreeRollUp?
                if also(SidebarLayoutBytes.hasRollUp) {
                    guard let blocked = u32(), let failed = u32(), let running = u32(), let unread = u32(), let total = u32() else { return nil }
                    rollUp = SidebarTreeRollUp(blocked: blocked, failed: failed, running: running, unread: unread, total: total)
                }
                var out = WorkspaceRowContent()
                if case let .workspace(id) = key, let content = shown(id) { out = content }
                out.treeDepth = treeDepth
                out.treeFold = also(SidebarLayoutBytes.hasTreeFold) ? (also(SidebarLayoutBytes.treeFoldCollapsed) ? .collapsed : .expanded) : nil
                out.rollUp = rollUp
                drawn = out
            }
            return SidebarRow(key: key, y: y, height: height, section: section, group: group, siblingIndex: siblingIndex,
                              parentIndex: parentIndex, isLastInGroup: on(SidebarLayoutBytes.lastInGroup),
                              isCollapsed: on(SidebarLayoutBytes.collapsed), childCount: childCount, groupColor: groupColor,
                              titlesProjects: on(SidebarLayoutBytes.titlesProjects), depth: depth,
                              standsForGroup: on(SidebarLayoutBytes.standsForGroup), content: drawn)
        }

        /// A run of `count` rows.
        mutating func rows(_ count: Int, content: (WorkspaceID) -> WorkspaceRowContent?) -> [SidebarRow]? {
            // A row is more than one byte: a count past the bytes left is refused before any row is read.
            guard has(count) else { return nil }
            var rows: [SidebarRow] = []
            rows.reserveCapacity(count)
            for _ in 0..<count {
                guard let row = self.row(after: rows.last, content: content) else { return nil }
                rows.append(row)
            }
            return rows
        }
    }
}
