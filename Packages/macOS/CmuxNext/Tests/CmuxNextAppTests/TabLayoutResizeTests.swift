import CoreGraphics
@testable import CmuxNextTabs
import Testing

/// SMOOTH-STRIP: `TabLayoutEngine.resized` (a strip whose width alone changes, in each frame of a pane spring or a
/// divider drag) gives the result a full `TabLayoutEngine.layout` of the same items gives at the new width: the same
/// slots, content width, standard width and share, for every kind of row and every width from 0 to past the widest.
@MainActor
@Suite struct TabLayoutResizeTests {
    /// The kinds of row the engine lays out.
    nonisolated enum Kind: String, CaseIterable, Sendable {
        case noTabs, oneTab, threeTabs, twelveTabs, pinnedAndUnpinned, onlyPinned, groupWithChip, collapsedGroup, compact, closingMode, fullWidthTab
    }

    struct Row {
        var items: [TabLayoutItem]
        var style: TabStripStyle = .chrome
        var closingModeWidth: CGFloat?
        var fullWidthTab: TabID?
    }

    static func tabs(_ count: Int, pinned: Int = 0) -> [TabLayoutItem] {
        (0..<count).map { TabLayoutItem(id: TabID("t\($0)"), isPinned: $0 < pinned) }
    }

    static func row(_ kind: Kind) -> Row {
        let group = TabGroupID("g")
        switch kind {
        case .noTabs: return Row(items: [])
        case .oneTab: return Row(items: tabs(1))
        case .threeTabs: return Row(items: tabs(3))
        case .twelveTabs: return Row(items: tabs(12))
        case .pinnedAndUnpinned: return Row(items: tabs(8, pinned: 3))
        case .onlyPinned: return Row(items: tabs(4, pinned: 4))
        case .groupWithChip:
            return Row(items: [TabLayoutItem(id: TabID("t0"), isPinned: true)]
                + [TabLayoutItem(id: .groupChip(group), groupID: group, fixedWidth: 57.5, isGroupChip: true)]
                + (1..<4).map { TabLayoutItem(id: TabID("t\($0)"), groupID: group) }
                + (4..<7).map { TabLayoutItem(id: TabID("t\($0)")) })
        case .collapsedGroup:
            return Row(items: [TabLayoutItem(id: .groupChip(group), groupID: group, fixedWidth: 40, isGroupChip: true)]
                + (0..<3).map { TabLayoutItem(id: TabID("t\($0)"), groupID: group, isCollapsed: true) }
                + (3..<6).map { TabLayoutItem(id: TabID("t\($0)")) })
        case .compact: return Row(items: tabs(6), style: .compact)
        case .closingMode: return Row(items: tabs(6), closingModeWidth: 413)
        case .fullWidthTab: return Row(items: tabs(5, pinned: 1), fullWidthTab: TabID("t2"))
        }
    }

    @Test(arguments: Kind.allCases)
    func aWidthChangeGivesAFullLayoutsResult(_ kind: Kind) {
        let row = Self.row(kind)
        let metrics = TabStripMetrics.standard
        func full(_ width: CGFloat) -> TabLayoutResult {
            TabLayoutEngine.layout(items: row.items, availableWidth: width, style: row.style, metrics: metrics,
                                   closingModeWidth: row.closingModeWidth, fullWidthTab: row.fullWidthTab)
        }
        var off: [String] = []
        var result = full(600)
        // A spring's widths: fractions, both ways, and big jumps between them.
        let widths: [CGFloat] = Array(stride(from: 0, through: 1600, by: 0.75)) + Array(stride(from: 1600, through: 0, by: -13.25)) + [640, 3, 1200.5, 0]
        for width in widths {
            result = TabLayoutEngine.resized(result, availableWidth: width, style: row.style, metrics: metrics, closingModeWidth: row.closingModeWidth)
            if result != full(width), off.count < 4 { off.append("at \(width): \(result) vs \(full(width))") }
        }
        #expect(off.isEmpty, "\(off)")
    }

    @Test func widthAccountingMatchesTheFilteredProjection() {
        let group = TabGroupID("g")
        let templates: [TabLayoutItem] = [
            .init(id: "t", isPinned: true),
            .init(id: "t"),
            .init(id: "t", groupID: group, fixedWidth: 57.5, isGroupChip: true),
            .init(id: "t", groupID: group, fixedWidth: 91.125, isCollapsed: true),
            .init(id: "t", isPinned: true, fixedWidth: 77.5, isCollapsed: true),
            .init(id: "t", groupID: group, isCollapsed: true),
            .init(id: "t", fixedWidth: 0)
        ]
        let metrics = TabStripMetrics.standard
        var rows: [[TabLayoutItem]] = [[]]
        var level = rows
        for _ in 0..<3 {
            level = level.flatMap { row in
                templates.map { template in
                    var item = template
                    item.id = TabID("t\(row.count)")
                    return row + [item]
                }
            }
            rows += level
        }
        for row in rows {
            let pinned = row.count(where: \.isPinned)
            let unpinned = row.filter { !$0.isPinned }
            let flexible = unpinned.filter { $0.fixedWidth == nil && !$0.isCollapsed }.count
            let fixed = unpinned.reduce(CGFloat(0)) { $0 + ($1.isCollapsed ? 0 : ($1.fixedWidth ?? 0)) }
            let gap = pinned > 0 && !unpinned.isEmpty ? metrics.pinnedGroupGap : 0
            let reserved = CGFloat(pinned) * metrics.pinnedTabWidth + gap + fixed
            let result = TabLayoutEngine.layout(items: row, availableWidth: 800, style: .chrome, metrics: metrics)
            #expect(result.flexibleCount == flexible)
            #expect(result.reservedWidth == reserved)
            #expect(result.share == TabLayoutEngine.rowShare(count: flexible, available: max(0, 800 - reserved), style: .chrome, metrics: metrics))
        }
    }
}
