import CoreGraphics
@testable import CmuxNextSidebar
import Testing

/// A document drag's questions answered from a window of the list's slots (`SidebarDocDragGeometry`) are the answers
/// the whole list gives (`SidebarDragGeometry` over every slot and the whole acceptance table, as every question was
/// sent before the window). Aziz 2026-12-07, about 1,400 workspaces: a group's drag "took a few seconds after the
/// start of the drag gesture to get moving".
@MainActor @Suite struct SidebarDocDragGeometryWindowTests {
    static let doc = SidebarDocDrag(item: { key in
        switch key {
        case let .workspace(id): "w_\(id.rawValue)"
        case let .group(id): "g_\(id.rawValue)"
        default: nil
        }
    }, section: { _ in "sec" }, begin: { _ in [:] }, drop: { _, _ in })

    /// What each slot takes: every third side refused, by the slot's key alone. `full` false: no table (all taken).
    static func table(_ slots: [SidebarDragGeometry.Slot], full: Bool) -> [String: SidebarDocAcceptance] {
        guard full else { return [:] }
        var table: [String: SidebarDocAcceptance] = [:]
        for slot in slots {
            let salt = SidebarDragWindowLists.salt(slot.key, 5)
            table[slot.item ?? slot.key] = SidebarDocAcceptance(before: salt % 3 != 0, into: salt % 4 != 0, after: salt % 5 != 0)
        }
        return table
    }

    /// The slots as the drag made them before the window: one pass over every row, the open header at each depth
    /// carried along.
    static func eagerSlots(_ layout: SidebarLayout, width: CGFloat) -> [SidebarDragGeometry.Slot] {
        var slots: [SidebarDragGeometry.Slot] = []
        var headerAtDepth: [Int: GroupID] = [:]
        for case var row in layout.rows {
            guard let section = doc.section(row.section) else { continue }
            if let header = row.standingHeader { row = header }
            let frame = CGRect(x: 0, y: row.y, width: width, height: row.height)
            switch row.key {
            case .workspace, .group, .item:
                guard let id = doc.item(row.key) else { continue }
                var parent: String?
                var kind = SidebarDragGeometry.Slot.Kind.row
                if case let .group(group) = row.key {
                    kind = .group
                    headerAtDepth = headerAtDepth.filter { $0.key < row.depth }
                    headerAtDepth[row.depth] = group
                    parent = row.depth > 0 ? headerAtDepth[row.depth - 1].flatMap { doc.item(.group($0)) } : nil
                } else {
                    parent = row.group.flatMap { doc.item(.group($0)) }
                }
                slots.append(.init(key: id, item: id, section: section, parent: parent, frame: frame, kind: kind,
                                   collapsed: kind == .group && row.isCollapsed))
            case .section, .emptySection:
                slots.append(.init(key: section, item: nil, section: section, frame: frame, kind: .section))
            case let .emptyGroup(group):
                guard let id = doc.item(.group(group)) else { continue }
                slots.append(.init(key: "empty:" + id, item: id, section: section, parent: id, frame: frame, kind: .emptyGroup))
            default:
                continue
            }
        }
        return slots
    }

    @Test func everyAnswerIsTheWholeListsAnswer() {
        for (count, full) in [(40, true), (40, false), (600, true), (600, false)] {
            sweep(count: count, full: full)
        }
    }

    /// Lists of about `count` rows, with an acceptance table (`full`) or none.
    private func sweep(count: Int, full: Bool) {
        for seed in 1...4 {
            var lists = SidebarDragWindowLists(seed: UInt64(seed * 131 + count))
            let layout = lists.layout(count)
            let eager = Self.eagerSlots(layout, width: 240)
            let table = Self.table(eager, full: full)
            let windowed = Self.doc.geometry(layout, width: 240, acceptance: table)
            #expect(windowed.all().map(\.slot) == eager, "a row's slot made alone is the one the pass over every row made (seed \(seed))")
            var whole = SidebarDragGeometry(slots: eager, acceptance: table)
            let outline = (indent: SidebarIndent(step: SidebarStyle.groupGutter), leading: CGFloat(8), width: CGFloat(224))
            for outlined in [false, true] {
                whole.outline = outlined ? outline : nil
                windowed.outline = outlined ? outline : nil
                for _ in 0..<150 {
                    let x = CGFloat.random(in: 0...240, using: &lists.random), y = CGFloat.random(in: -40...(layout.totalHeight + 80), using: &lists.random)
                    let point = CGPoint(x: x, y: y)
                    guard windowed.hit(point) == whole.hit(point) else {
                        Issue.record("hit at \(point): \(String(describing: windowed.hit(point))), the whole list's \(String(describing: whole.hit(point))) (seed \(seed), outline \(outlined))")
                        return
                    }
                    let top = point.y - 14, up = Bool.random(using: &lists.random), reversing = Bool.random(using: &lists.random)
                    let gapY: CGFloat? = Bool.random(using: &lists.random) ? CGFloat.random(in: 0...layout.totalHeight, using: &lists.random) : nil
                    let current = whole.hit(CGPoint(x: point.x, y: point.y + 20))?.target
                    let edge = windowed.edgeY(top: top, bottom: top + 28, x: point.x, movingUp: up, gapY: gapY, gapHeight: 28, current: current, reversing: reversing)
                    let wholeEdge = whole.edgeY(top: top, bottom: top + 28, x: point.x, movingUp: up, gapY: gapY, gapHeight: 28, current: current, reversing: reversing)
                    guard edge == wholeEdge else {
                        Issue.record("edgeY at \(point): \(String(describing: edge)), the whole list's \(String(describing: wholeEdge)) (seed \(seed), up \(up), gap \(String(describing: gapY)))")
                        return
                    }
                }
            }
            // A drop beside a row's slot: asked with that slot alone.
            for index in layout.rows.indices {
                for entry in windowed.entries(at: index) {
                    for after in [false, true] {
                        #expect(windowed.beside(row: index, key: entry.slot.key, after: after) == whole.beside(entry.slot.key, after: after),
                                "beside \(entry.slot.key), after \(after), seed \(seed)")
                    }
                }
            }
        }
    }
}
