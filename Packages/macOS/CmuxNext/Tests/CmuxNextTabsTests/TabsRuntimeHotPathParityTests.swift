import CoreGraphics
@testable import CmuxNextTabs
import Foundation
import Testing

struct TabsRuntimeHotPathParityTests {
    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        mutating func int(in range: Range<Int>) -> Int {
            range.lowerBound + Int(next() % UInt64(range.count))
        }
        mutating func bool() -> Bool { (next() & 1) == 1 }
    }

    // MARK: - TabGroupOrdering.normalized & layoutItems

    private static func refNormalized(_ tabs: [TabItem], groups: Set<TabGroupID>) -> [TabItem] {
        var pinned: [TabItem] = []
        var units: [[TabItem]] = []
        var unitOfGroup: [TabGroupID: Int] = [:]
        for var tab in tabs {
            if tab.isPinned || tab.groupID.map({ !groups.contains($0) }) == true { tab.groupID = nil }
            if tab.isPinned {
                pinned.append(tab)
            } else if let group = tab.groupID, let unit = unitOfGroup[group] {
                units[unit].append(tab)
            } else {
                if let group = tab.groupID { unitOfGroup[group] = units.count }
                units.append([tab])
            }
        }
        return pinned + units.flatMap(\.self)
    }

    @Test("TabGroupOrdering.normalized and layoutItems match reference across 300 fuzz permutations")
    func groupOrderingParity() {
        var rng = SplitMix64(state: 0x35B001)
        let groupPool: [TabGroupID?] = [nil, nil, TabGroupID("g1"), TabGroupID("g2"), TabGroupID("g3"), TabGroupID("stale")]
        for _ in 0..<300 {
            let count = rng.int(in: 0..<35)
            var tabs: [TabItem] = []
            for i in 0..<count {
                let pinned = rng.int(in: 0..<5) == 0
                let gid = groupPool[rng.int(in: 0..<groupPool.count)]
                tabs.append(TabItem(id: TabID("t\(i)"), title: "Tab \(i)", isPinned: pinned, groupID: gid))
            }
            let activeGroups: Set<TabGroupID> = rng.bool() ? [TabGroupID("g1"), TabGroupID("g2"), TabGroupID("g3")] : []
            let expected = Self.refNormalized(tabs, groups: activeGroups)
            let actual = TabGroupOrdering.normalized(tabs, groups: activeGroups)
            #expect(actual == expected)
            // Idempotency check (exercises alreadyNormalized zero-alloc fast path)
            #expect(TabGroupOrdering.normalized(actual, groups: activeGroups) == expected)

            let groupItems: [TabGroupID: TabGroupItem] = Dictionary(uniqueKeysWithValues: activeGroups.map {
                ($0, TabGroupItem(id: $0, name: $0.rawValue, isCollapsed: rng.bool()))
            })
            let chips = Dictionary(uniqueKeysWithValues: activeGroups.map { ($0, CGFloat(44)) })
            let items = TabGroupOrdering.layoutItems(actual, groups: groupItems, selectedID: actual.first?.id, chipWidths: chips)
            let expectedChipCount = activeGroups.filter { g in actual.contains { !$0.isPinned && $0.groupID == g } }.count
            #expect(items.count == actual.count + expectedChipCount)
        }
    }

    // MARK: - TabLayoutEngine.layout

    private static func refLayout(
        items: [TabLayoutItem],
        availableWidth: CGFloat,
        style: TabStripStyle,
        metrics: TabStripMetrics
    ) -> TabLayoutResult {
        let available = max(0, availableWidth)
        let pinnedCount = items.count(where: \.isPinned)
        let unpinned = items.filter { !$0.isPinned }
        let flexible = unpinned.filter { $0.fixedWidth == nil && !$0.isCollapsed }
        let fixedTotal = unpinned.reduce(CGFloat(0)) { $0 + ($1.isCollapsed ? 0 : ($1.fixedWidth ?? 0)) }
        let gap = (pinnedCount > 0 && !unpinned.isEmpty) ? metrics.pinnedGroupGap : 0
        let reserved = CGFloat(pinnedCount) * metrics.pinnedTabWidth + gap + fixedTotal
        let share = TabLayoutEngine.rowShare(count: flexible.count, available: max(0, available - reserved), style: style, metrics: metrics)
        var slots: [TabLayoutSlot] = []
        var x: CGFloat = 0
        var fi = 0
        var prevPinned = false
        for item in items {
            if !item.isPinned, prevPinned { x += metrics.pinnedGroupGap }
            let w: CGFloat
            if item.isPinned { w = metrics.pinnedTabWidth }
            else if item.isCollapsed { w = 0 }
            else if let fixed = item.fixedWidth { w = fixed }
            else { w = share.width(at: fi); fi += 1 }
            slots.append(TabLayoutSlot(
                id: item.id, x: x, width: w, isPinned: item.isPinned, groupID: item.groupID,
                isGroupChip: item.isGroupChip, isCollapsed: item.isCollapsed,
                isFlexible: !item.isPinned && !item.isCollapsed && item.fixedWidth == nil
            ))
            x += w
            prevPinned = item.isPinned
        }
        return TabLayoutResult(
            slots: slots, contentWidth: x, standardWidth: share.standardWidth(count: flexible.count),
            availableWidth: available, share: share, flexibleCount: flexible.count, reservedWidth: reserved
        )
    }

    @Test("TabLayoutEngine.layout matches reference across 200 random strip layouts")
    func layoutEngineParity() {
        var rng = SplitMix64(state: 0x35B002)
        for _ in 0..<200 {
            let pinnedCount = rng.int(in: 0..<6)
            let unpinnedCount = rng.int(in: 0..<25)
            var items: [TabLayoutItem] = []
            for i in 0..<pinnedCount {
                items.append(TabLayoutItem(id: TabID("p\(i)"), isPinned: true))
            }
            for i in 0..<unpinnedCount {
                let kind = rng.int(in: 0..<6)
                if kind == 0 {
                    items.append(TabLayoutItem(id: .groupChip(TabGroupID("g\(i)")), groupID: TabGroupID("g\(i)"), fixedWidth: 48, isGroupChip: true))
                } else {
                    items.append(TabLayoutItem(id: TabID("u\(i)"), isCollapsed: kind == 1))
                }
            }
            let width = CGFloat(rng.int(in: 120..<1800))
            let style: TabStripStyle = rng.bool() ? .chrome : .compact
            let actual = TabLayoutEngine.layout(items: items, availableWidth: width, style: style)
            let expected = Self.refLayout(items: items, availableWidth: width, style: style, metrics: .standard)
            #expect(actual == expected)
        }
    }

    // MARK: - TabStripModel & TabStripModel+PinnedClose

    @Test("TabStripModel take, pinnedFirst, hiddenTabs, tabGroups, and adjacentVisibleTab parity")
    func tabStripModelParity() {
        let gOpen = TabGroupItem(id: TabGroupID("open"), name: "Open", isCollapsed: false)
        let gClosed = TabGroupItem(id: TabGroupID("closed"), name: "Closed", isCollapsed: true)
        let tabs = [
            TabItem(id: TabID("p1"), title: "P1", isPinned: true),
            TabItem(id: TabID("t1"), title: "T1", groupID: gOpen.id),
            TabItem(id: TabID("t2"), title: "T2", groupID: gClosed.id),
            TabItem(id: TabID("t3"), title: "T3", groupID: gClosed.id),
            TabItem(id: TabID("t4"), title: "T4"),
        ]
        let model = TabStripModel(tabs: tabs, groups: [gOpen, gClosed], selectedID: TabID("t1"))
        #expect(model.hiddenTabs == ["t2", "t3"])
        #expect(model.tabGroups == ["t1": "open", "t2": "closed", "t3": "closed"])
        #expect(model.visibleOrderedTabs.map(\.id) == [TabID("p1"), TabID("t1"), TabID("t4")])
        #expect(model.adjacentVisibleTab(from: TabID("t1"), offset: 1) == TabID("t4"))
        #expect(model.adjacentVisibleTab(from: TabID("t1"), offset: -1) == TabID("p1"))
        #expect(model.adjacentVisibleTab(from: TabID("t2"), offset: 1) == TabID("t4"))
        #expect(model.adjacentVisibleTab(from: TabID("t2"), offset: -1) == TabID("t1"))
        #expect(model.adjacentVisibleTab(from: nil, offset: 1) == TabID("p1"))
        #expect(model.adjacentVisibleTab(from: nil, offset: -1) == TabID("t4"))

        // No collapsed groups fast path (arbitrary wrap offsets)
        let openModel = TabStripModel(tabs: tabs, groups: [gOpen], selectedID: TabID("t1"))
        #expect(openModel.hiddenTabs.isEmpty)
        for offset in [-17, -5, -1, 1, 2, 5, 17] {
            let ordered = openModel.orderedTabs
            let count = ordered.count
            let start = ordered.firstIndex { $0.id == TabID("t1") } ?? 0
            let expected = ordered[((start + offset) % count + count) % count].id
            #expect(openModel.adjacentVisibleTab(from: TabID("t1"), offset: offset) == expected)
        }

        // take(_:movedAway:) departure tracking
        model.take([tabs[0], tabs[1], tabs[4]], movedAway: { $0 == TabID("t2") })
        #expect(model.departures.contains(TabID("t2")))
        #expect(!model.departures.contains(TabID("t3")))
        model.take(tabs, movedAway: { _ in false })
        #expect(!model.departures.contains(TabID("t2")))
    }

    // MARK: - VerticalTabListLayout

    private static func refVerticalSlot(layout: VerticalTabListLayout, at point: CGPoint, dragging dragged: TabItem) -> VerticalTabListLayout.Slot {
        let metrics = layout.metrics
        let rowWidth = max(0, layout.width - 2 * metrics.padding)
        if dragged.isPinned {
            let tiles = layout.rows.filter { if case .pinned = $0.kind { true } else { false } }
            let mark: CGFloat = 2
            let vertical = layout.pinnedColumns > 1
            for tile in tiles {
                let f = tile.frame
                let before = point.y < f.minY || (point.y <= f.maxY && (vertical ? point.x < f.midX : point.y < f.midY))
                guard before, let index = tile.index else { continue }
                let indicator = vertical ? CGRect(x: f.minX - (metrics.tileSpacing + mark) / 2, y: f.minY, width: mark, height: f.height)
                    : CGRect(x: f.minX, y: f.minY - (metrics.tileSpacing + mark) / 2, width: f.width, height: mark)
                return .init(index: index, group: nil, indicator: indicator)
            }
            let count = layout.tabs.filter(\.isPinned).count
            guard let f = tiles.last?.frame else { return .init(index: 0, group: nil, indicator: .zero) }
            let indicator = vertical ? CGRect(x: f.maxX + (metrics.tileSpacing - mark) / 2, y: f.minY, width: mark, height: f.height)
                : CGRect(x: f.minX, y: f.maxY + (metrics.tileSpacing - mark) / 2, width: f.width, height: mark)
            return .init(index: count, group: nil, indicator: indicator)
        }
        let candidates = layout.rows.filter { row in
            switch row.kind {
            case .tab, .groupHeader: true
            default: false
            }
        }
        let gap = metrics.rowSpacing
        func above(_ f: CGRect) -> CGRect { CGRect(x: f.minX, y: f.minY - (gap + 2) / 2, width: f.width, height: 2) }
        func below(_ f: CGRect) -> CGRect { CGRect(x: f.minX, y: f.maxY + (gap - 2) / 2, width: f.width, height: 2) }
        for (position, row) in candidates.enumerated() {
            let f = row.frame
            switch row.kind {
            case .groupHeader(let id):
                guard let first = layout.tabs.firstIndex(where: { $0.groupID == id && !$0.isPinned }) else { continue }
                if point.y < f.midY { return .init(index: first, group: nil, indicator: above(f)) }
                let open = layout.groups.first(where: { $0.id == id })?.isCollapsed == false
                if open, point.y < f.maxY + gap {
                    let mark = below(f)
                    return .init(index: first, group: id, indicator: CGRect(x: mark.minX + metrics.groupIndent, y: mark.minY,
                                                                            width: max(0, mark.width - metrics.groupIndent), height: mark.height))
                }
            case .tab:
                guard let index = row.index else { continue }
                if point.y < f.midY { return .init(index: index, group: row.group, indicator: above(f)) }
                if let group = row.group, point.y <= f.maxY + gap / 2 {
                    let next = candidates.indices.contains(position + 1) ? candidates[position + 1] : nil
                    if next?.group != group || next.map({ if case .groupHeader = $0.kind { true } else { false } }) == true {
                        return .init(index: index + 1, group: group, indicator: below(f))
                    }
                }
            default:
                continue
            }
        }
        let pinnedCount = layout.tabs.filter(\.isPinned).count
        let end = layout.tabs.isEmpty ? 0 : layout.tabs.count
        let indicator = candidates.last.map { row in
            CGRect(x: metrics.padding, y: row.frame.maxY + (gap - 2) / 2, width: rowWidth, height: 2)
        } ?? CGRect(x: metrics.padding, y: metrics.verticalPadding, width: rowWidth, height: 2)
        return .init(index: max(end, pinnedCount), group: nil, indicator: indicator)
    }

    @Test("VerticalTabListLayout slot(at:dragging:) matches reference across 400 pointer points")
    func verticalTabListLayoutParity() {
        let groups = [
            TabGroupItem(id: TabGroupID("g1"), name: "One", isCollapsed: false),
            TabGroupItem(id: TabGroupID("g2"), name: "Two", isCollapsed: true),
            TabGroupItem(id: TabGroupID("g3"), name: "Three", isCollapsed: false),
        ]
        let tabs = [
            TabItem(id: TabID("p0"), title: "P0", isPinned: true),
            TabItem(id: TabID("p1"), title: "P1", isPinned: true),
            TabItem(id: TabID("p2"), title: "P2", isPinned: true),
            TabItem(id: TabID("p3"), title: "P3", isPinned: true),
            TabItem(id: TabID("p4"), title: "P4", isPinned: true),
            TabItem(id: TabID("t0"), title: "T0"),
            TabItem(id: TabID("t1"), title: "T1", groupID: TabGroupID("g1")),
            TabItem(id: TabID("t2"), title: "T2", groupID: TabGroupID("g1")),
            TabItem(id: TabID("t3"), title: "T3", groupID: TabGroupID("g2")),
            TabItem(id: TabID("t4"), title: "T4", groupID: TabGroupID("g3")),
            TabItem(id: TabID("t5"), title: "T5"),
        ]
        for iconsOnly in [false, true] {
            let layout = VerticalTabListLayout(
                tabs: tabs, groups: groups, showsNewTab: true, iconsOnly: iconsOnly,
                width: iconsOnly ? 48 : 240, metrics: VerticalTabListMetrics()
            )
            let draggedPinned = tabs[0]
            let draggedUnpinned = tabs[5]
            for yi in stride(from: -10, through: Int(layout.contentHeight) + 30, by: 3) {
                for xi in [10, 40, 120, 210] {
                    let pt = CGPoint(x: CGFloat(xi), y: CGFloat(yi))
                    #expect(layout.slot(at: pt, dragging: draggedPinned) == Self.refVerticalSlot(layout: layout, at: pt, dragging: draggedPinned))
                    #expect(layout.slot(at: pt, dragging: draggedUnpinned) == Self.refVerticalSlot(layout: layout, at: pt, dragging: draggedUnpinned))
                }
            }
        }
    }

    // MARK: - TabHoverCardLines

    private static func refOneLine(_ text: String) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return nil }
        let line = words.joined(separator: " ")
        return line.count <= TabHoverCardLines.maxLatest ? line : String(line.prefix(TabHoverCardLines.maxLatest - 1)) + "…"
    }

    @Test("TabHoverCardLines oneLine, isBlank, and host match reference across edge and Unicode inputs")
    func hoverCardLinesParity() {
        let exact240 = String(repeating: "a", count: 240)
        let exact241 = String(repeating: "a", count: 241)
        let boundarySpace = String(repeating: "a", count: 239) + "   b"
        let boundaryExact = String(repeating: "a", count: 238) + "   b"
        let longText = (0..<200).map { "word\($0) café🚀" }.joined(separator: " \n\t ")
        let samples = [
            "", "   \n\t  ", "hello", "  hello   world\n\tthere  ",
            exact240, exact241, "  " + exact240 + "  ",
            boundarySpace, boundaryExact, longText,
            "e\u{0301} " + String(repeating: "x", count: 250),
        ]
        for s in samples {
            #expect(TabHoverCardLines.oneLine(s) == Self.refOneLine(s), "oneLine mismatch for len=\(s.count)")
        }

        let addrs = ["", "about", "about:", "ABOUT:blank", "AbOuT:srcdoc", "https://www.cmux.com/docs", "https://cmux.com", "not a url"]
        for a in addrs {
            #expect(TabHoverCardLines.isBlank(a) == a.lowercased().hasPrefix("about:"))
        }
        #expect(TabHoverCardLines.host("ABOUT:blank") == nil)
        #expect(TabHoverCardLines.host("https://www.cmux.com/docs") == "cmux.com")
        #expect(TabHoverCardLines.host("https://cmux.com/docs") == "cmux.com")
    }

    // MARK: - TabSelectionMove & AgentTabMap

    private static func refMoving(order: [TabID], pinned: Set<TabID>, selection: Set<TabID>, to index: Int) -> [TabID] {
        let rest = order.filter { !selection.contains($0) }
        let restPinned = rest.filter(pinned.contains), restUnpinned = rest.filter { !pinned.contains($0) }
        let movedPinned = order.filter { selection.contains($0) && pinned.contains($0) }
        let movedUnpinned = order.filter { selection.contains($0) && !pinned.contains($0) }
        let pinnedAt = min(max(index, 0), restPinned.count)
        let unpinnedAt = min(max(index - restPinned.count, 0), restUnpinned.count)
        var result = Array(restPinned[..<pinnedAt])
        result += movedPinned
        result += restPinned[pinnedAt...]
        result += restUnpinned[..<unpinnedAt]
        result += movedUnpinned
        result += restUnpinned[unpinnedAt...]
        return result
    }

    @Test("TabSelectionMove and AgentTabMap match reference across fuzz cases")
    func selectionMoveAndAgentTabMapParity() {
        var rng = SplitMix64(state: 0x35B003)
        for _ in 0..<200 {
            let pinnedCount = rng.int(in: 0..<6)
            let unpinnedCount = rng.int(in: 0..<18)
            var order: [TabID] = []
            var pinned = Set<TabID>()
            for i in 0..<pinnedCount {
                let id = TabID("p\(i)")
                order.append(id)
                pinned.insert(id)
            }
            for i in 0..<unpinnedCount {
                order.append(TabID("u\(i)"))
            }
            var sel = Set<TabID>()
            for id in order where rng.int(in: 0..<3) == 0 { sel.insert(id) }
            let move = TabSelectionMove(order: order, pinned: pinned)
            for idx in [-1, 0, 1, pinnedCount, order.count / 2, order.count + 2] {
                #expect(move.moving(sel, to: idx) == Self.refMoving(order: order, pinned: pinned, selection: sel, to: idx))
            }
        }

        // AgentTabMap.duplicateIDs, unambiguousIDs, firstMarked
        let keys = [
            AgentTabKey(machine: "m1", key: "k1"),
            AgentTabKey(machine: "m1", key: "k1"), // duplicate same machine -> NOT a duplicate ID
            AgentTabKey(machine: "m1", key: "k2"),
            AgentTabKey(machine: "m2", key: "k2"), // two machines -> duplicate ID
            AgentTabKey(machine: "m3", key: "k3"),
        ]
        #expect(AgentTabMap<Int>.duplicateIDs(keys) == ["k2"])

        var map = AgentTabMap<Int>(marking: { $0 >= 10 })
        map[AgentTabKey(machine: "m1", key: "k1")] = 5
        map[AgentTabKey(machine: "m1", key: "k2")] = 10
        map[AgentTabKey(machine: "m2", key: "k2")] = 20
        map[AgentTabKey(machine: "m3", key: "k3")] = 30
        #expect(map.unambiguousIDs == ["k1": 5, "k3": 30])

        let preferred = map.firstMarked(first: "k3", take: false) { _, _ in true }
        #expect(preferred?.key == AgentTabKey(machine: "m3", key: "k3"))
        let taken = map.firstMarked(first: "k3", take: true) { _, _ in true }
        #expect(taken?.key == AgentTabKey(machine: "m3", key: "k3"))
        #expect(map[AgentTabKey(machine: "m3", key: "k3")] == nil)
    }
}
