#if os(iOS)
import UIKit

/// Engine A's transcript geometry: one section per turn, and each row's height known before the row
/// is shown (a native row's off-main layout, or a SwiftUI row measured once; an estimate only until
/// one of those lands, for rows far from the reader). The compositional layout reads its frames from
/// here, so the engine knows where every row is without asking the collection view: a prepend, or a
/// height change above the reader, moves the offset by exactly that change in the same main-thread
/// turn, before any frame is drawn.
///
/// Updates are incremental: a section's height is summed again only when one of its rows changed,
/// and the tops after it are re-summed over sections (not rows). A streamed token costs the last
/// section's rows, not the transcript's.
@MainActor
final class EngineAGeometry {
    struct Row: Equatable {
        var id: String
        /// Space above the row.
        var gap: CGFloat
        var height: CGFloat
        /// The height is the row's real one (laid out or measured), not an estimate.
        var exact: Bool
    }

    struct Section {
        var id: String
        var rows: [Row]
        /// Content y of the section's top.
        var top: CGFloat = 0
        /// Its gaps and rows, plus the trailing gap for the last section.
        var height: CGFloat = 0
        /// Changes whenever the section's frames change (the layout's section cache key).
        var version = 0
    }

    private(set) var sections: [Section] = []
    private var sectionIndex: [String: Int] = [:]
    /// Each row's section (by id) and item.
    private var location: [String: (section: String, item: Int)] = [:]
    /// Sections whose height must be summed again.
    private var heightDirty: Set<String> = []
    /// The first section whose top may have moved.
    private var topsFrom: Int?
    private var versionCounter = 0
    /// Space under the last row.
    var trailingGap: CGFloat = 24 {
        didSet {
            guard trailingGap != oldValue, let last = sections.last else { return }
            heightDirty.insert(last.id)
            topsFrom = min(topsFrom ?? sections.count - 1, sections.count - 1)
        }
    }
    private var storedContentHeight: CGFloat = 0
    var contentHeight: CGFloat {
        resolve()
        return storedContentHeight
    }

    var rowCount: Int { location.count }
    var isEmpty: Bool { sections.isEmpty }

    /// One section as the list passes it: its rows, or nil to keep the rows it has (an unchanged
    /// turn: no rows are built, copied or compared for it).
    struct Entry {
        var id: String
        var rows: [Row]?
    }

    /// Replaces the sections, in order. A section passed with nil rows, or with rows equal to its own,
    /// keeps its version (the layout reuses what it built for it), wherever it moved to. Returns
    /// whether anything changed.
    @discardableResult
    func set(_ new: [Entry]) -> Bool {
        var next: [Section] = []
        next.reserveCapacity(new.count)
        var changed = false
        var firstMoved: Int?
        var seen = Set<String>()
        seen.reserveCapacity(new.count)
        for entry in new where seen.insert(entry.id).inserted {
            let index = next.count
            if let oldIndex = sectionIndex[entry.id], oldIndex < sections.count {
                var section = sections[oldIndex]
                if let rows = entry.rows, section.rows != rows {
                    let newIDs = Set(rows.map(\.id))
                    for row in section.rows where !newIDs.contains(row.id) && location[row.id]?.section == entry.id {
                        location[row.id] = nil
                    }
                    for (item, row) in rows.enumerated() { location[row.id] = (entry.id, item) }
                    section.rows = rows
                    heightDirty.insert(entry.id)
                    changed = true
                    firstMoved = min(firstMoved ?? index, index)
                }
                if oldIndex != index {
                    firstMoved = min(firstMoved ?? index, index)
                    changed = true
                }
                if !section.rows.isEmpty { next.append(section) }
                continue
            }
            guard let rows = entry.rows, !rows.isEmpty else { continue }
            versionCounter += 1
            for (item, row) in rows.enumerated() { location[row.id] = (entry.id, item) }
            next.append(Section(id: entry.id, rows: rows, version: versionCounter))
            heightDirty.insert(entry.id)
            firstMoved = min(firstMoved ?? index, index)
            changed = true
        }
        // Sections that left: their rows go.
        for old in sections where !seen.contains(old.id) {
            for row in old.rows where location[row.id]?.section == old.id { location[row.id] = nil }
            heightDirty.remove(old.id)
            changed = true
        }
        guard changed || next.count != sections.count else { return false }
        if next.count != sections.count { firstMoved = min(firstMoved ?? 0, max(0, min(next.count, sections.count) - 1)) }
        // The last section carries the trailing gap: a new last section changes the one before it too.
        let oldLast = sections.last?.id
        sections = next
        sectionIndex = Dictionary(next.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        if let oldLast, oldLast != sections.last?.id, sectionIndex[oldLast] != nil { heightDirty.insert(oldLast) }
        if let last = sections.last { heightDirty.insert(last.id) }
        if let firstMoved { topsFrom = min(topsFrom ?? firstMoved, firstMoved) }
        if let index = sections.indices.last { topsFrom = min(topsFrom ?? index, index) }
        return true
    }

    /// `set` with every section's rows given (tests).
    @discardableResult
    func set(_ new: [(id: String, rows: [Row])]) -> Bool {
        set(new.map { Entry(id: $0.id, rows: $0.rows) })
    }

    /// Sets one row's height. Whether its frame changed.
    @discardableResult
    func setHeight(_ id: String, _ height: CGFloat, exact: Bool) -> Bool {
        guard let at = location[id], let s = sectionIndex[at.section], at.item < sections[s].rows.count else { return false }
        var row = sections[s].rows[at.item]
        let moved = abs(row.height - height) > 0.25
        guard moved || row.exact != exact else { return false }
        if moved { row.height = height }
        row.exact = exact
        sections[s].rows[at.item] = row
        if moved {
            heightDirty.insert(at.section)
            topsFrom = min(topsFrom ?? s, s)
        }
        return moved
    }

    /// Sums the dirty sections' heights and the tops after the first moved section.
    func resolve() {
        guard !heightDirty.isEmpty || topsFrom != nil else { return }
        let last = sections.count - 1
        for id in heightDirty {
            guard let index = sectionIndex[id] else { continue }
            var height: CGFloat = 0
            for row in sections[index].rows { height += row.gap + row.height }
            if index == last { height += trailingGap }
            // A new version even for the same total: a row inside may have grown while another shrank.
            versionCounter += 1
            sections[index].version = versionCounter
            sections[index].height = height
            topsFrom = min(topsFrom ?? index, index)
        }
        heightDirty = []
        let from = min(topsFrom ?? sections.count, sections.count)
        topsFrom = nil
        var top = from > 0 ? sections[from - 1].top + sections[from - 1].height : 0
        if from < sections.count {
            for index in from..<sections.count {
                sections[index].top = top
                top += sections[index].height
            }
        }
        storedContentHeight = sections.last.map { $0.top + $0.height } ?? 0
    }

    func row(_ id: String) -> Row? {
        guard let at = location[id], let s = sectionIndex[at.section], at.item < sections[s].rows.count else { return nil }
        return sections[s].rows[at.item]
    }

    func contains(_ id: String) -> Bool { location[id] != nil }

    func indexPath(of id: String) -> IndexPath? {
        guard let at = location[id], let s = sectionIndex[at.section] else { return nil }
        return IndexPath(item: at.item, section: s)
    }

    func id(at indexPath: IndexPath) -> String? {
        guard indexPath.section < sections.count, indexPath.item < sections[indexPath.section].rows.count else { return nil }
        return sections[indexPath.section].rows[indexPath.item].id
    }

    /// Content y of the row's top (after its gap).
    func top(of id: String) -> CGFloat? {
        resolve()
        guard let at = location[id], let s = sectionIndex[at.section] else { return nil }
        let section = sections[s]
        var y = section.top
        for item in 0...min(at.item, section.rows.count - 1) {
            y += section.rows[item].gap
            if item < at.item { y += section.rows[item].height }
        }
        return y
    }

    func height(of id: String) -> CGFloat? { row(id)?.height }

    /// The section `id` as laid out now (its top and height resolved).
    func section(_ id: String) -> Section? {
        resolve()
        return sectionIndex[id].map { sections[$0] }
    }

    private func firstSection(endingAfter y: CGFloat) -> Int {
        var low = 0, high = sections.count - 1
        while low < high {
            let mid = (low + high) / 2
            if sections[mid].top + sections[mid].height <= y { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// The first row whose bottom is below content y `y`, with its top: the row the reader is on.
    func firstRow(below y: CGFloat) -> (id: String, top: CGFloat)? {
        resolve()
        guard !sections.isEmpty else { return nil }
        for index in firstSection(endingAfter: y)..<sections.count {
            var top = sections[index].top
            for row in sections[index].rows {
                top += row.gap
                if top + row.height > y { return (row.id, top) }
                top += row.height
            }
        }
        return nil
    }

    /// The row that holds the reader's place in a viewport from content y `top` to `bottom`: the first
    /// row whose top is inside it (a row that changes height above it, or comes in above it, moves
    /// nothing the reader sees once the offset moves by the change), or, when one row covers the whole
    /// viewport, that row (its own growth below the screen moves nothing either).
    func anchor(top: CGFloat, bottom: CGFloat) -> (id: String, top: CGFloat)? {
        resolve()
        guard let containing = firstRow(below: top) else { return nil }
        if containing.top >= top - 0.5 { return containing }
        guard let next = firstRow(below: containing.top + max(height(of: containing.id) ?? 0, 0) + 0.25),
              next.id != containing.id, next.top <= bottom else { return containing }
        return next
    }

    /// Rows whose frames meet content y `minY...maxY`, top first.
    func rows(from minY: CGFloat, to maxY: CGFloat) -> [(id: String, top: CGFloat, height: CGFloat, exact: Bool)] {
        resolve()
        guard !sections.isEmpty, maxY >= minY else { return [] }
        var out: [(String, CGFloat, CGFloat, Bool)] = []
        for index in firstSection(endingAfter: minY)..<sections.count {
            guard sections[index].top <= maxY else { break }
            var top = sections[index].top
            for row in sections[index].rows {
                top += row.gap
                if top + row.height >= minY, top <= maxY { out.append((row.id, top, row.height, row.exact)) }
                top += row.height
            }
        }
        return out
    }

    /// The rows of the newest sections, newest first, up to `limit`.
    func newestRows(_ limit: Int) -> [String] {
        var out: [String] = []
        for section in sections.reversed() {
            for row in section.rows.reversed() {
                out.append(row.id)
                if out.count >= limit { return out }
            }
        }
        return out
    }

    /// Every row id, top first.
    var allRowIDs: [String] { sections.flatMap { $0.rows.map(\.id) } }
}
#endif
