import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxVisibleRows
import Foundation
import Observation
import Testing

@MainActor @Suite struct SidebarGeometryAndViewportFeedTests {
    @Observable @MainActor final class FakeRowModel {
        let id: WorkspaceID
        var title: String
        init(id: WorkspaceID, title: String) { self.id = id; self.title = title }
    }

    @Test func geometryAdapterMatchesSidebarLayoutMakeAcrossDensities() {
        let count = 200
        let workspaces = (0..<count).map { i in
            SidebarWorkspace(id: WorkspaceID("ws-\(i)"), machineID: MachineID("local"), title: "Workspace \(i)")
        }
        let section = SidebarSection(kind: .custom(SidebarCustomSection(id: "local", title: "Workspaces")), nodes: workspaces.map { .workspace($0) })
        let compact = SidebarLayoutMetrics(
            topPadding: 4, bottomPadding: 8, sectionHeaderHeight: 22, sectionSpacing: 8,
            rowHeight: 26, rowHeightWithSubtitle: 40, rowSpacing: 1, emptySectionHeight: 24
        )
        let spacious = SidebarLayoutMetrics(
            topPadding: 10, bottomPadding: 16, sectionHeaderHeight: 28, sectionSpacing: 16,
            rowHeight: 36, rowHeightWithSubtitle: 54, rowSpacing: 4, emptySectionHeight: 32
        )
        let opts = SidebarLayoutOptions()
        var layout = SidebarLayout.make(sections: [section], metrics: compact, options: opts)
        let expectedSpacious = SidebarLayout.make(sections: [section], metrics: spacious, options: opts)

        let adapter = SidebarGeometryAdapter()
        adapter.sync(layout: layout, metrics: compact, options: opts)
        #expect(adapter.applyMetrics(spacious, options: opts, to: &layout))
        #expect(abs(layout.totalHeight - expectedSpacious.totalHeight) < 1e-6)

        // Spot-check hit testing and frame lookup across the list after O(1) density reprojection.
        for i in stride(from: 0, to: expectedSpacious.rows.count, by: 13) {
            let expected = expectedSpacious.rows[i]
            let resolved = adapter.resolvedRow(at: i, in: &layout)
            #expect(abs(resolved.y - expected.y) < 1e-6)
            #expect(abs(resolved.height - expected.height) < 1e-6)
            let hit = layout.row(at: expected.y + expected.height * 0.5)
            #expect(hit?.key == expected.key)
        }
    }

    @Test func viewportVirtualizedRowFeedArmsOnlyVisibleRowsAndIgnoresOffscreenChurn() async {
        let count = 250
        let models = (0..<count).map { FakeRowModel(id: WorkspaceID("ws-\($0)"), title: "WS \($0)") }
        var mapCalls = 0
        var delivered: [[SidebarWorkspace]] = []
        let feed = SidebarRowFeed()
        feed.onChange = { delivered.append($0) }

        let visible: Set<WorkspaceID> = Set((0..<30).map { WorkspaceID("ws-\($0)") })
        feed.setViewport(visible)
        feed.beginPass(inputs: 1)
        let nodes = models.map { m in
            SidebarNode.workspace(feed.row(m.id, machine: MachineID("local")) {
                mapCalls += 1
                return SidebarWorkspace(id: m.id, machineID: MachineID("local"), title: m.title)
            })
        }
        let section = SidebarSection(kind: .custom(SidebarCustomSection(id: "local", title: "Local")), nodes: nodes)
        _ = feed.fill([section])

        // Only the 30 visible rows stay armed with live Observation tracking.
        #expect(feed.armedRowCount == 30)

        // Mutating an off-screen row triggers 0 maps and 0 change deliveries.
        mapCalls = 0
        delivered.removeAll()
        models[200].title = "Offscreen Tick"
        await Task.yield()
        await Task.yield()
        #expect(mapCalls == 0)
        #expect(delivered.isEmpty)

        // Mutating a visible row maps that row and stamps a non-zero contentVersion for O(1) RowContentCache.
        models[5].title = "Visible Updated"
        await Task.yield()
        await Task.yield()
        #expect(mapCalls == 1)
        #expect(delivered.last?.first?.title == "Visible Updated")
        #expect((delivered.last?.first?.contentVersion.value ?? 0) > 0)

        // Scrolling row 200 into the viewport immediately wakes it and delivers its updated title.
        let scrolled: Set<WorkspaceID> = Set((185..<215).map { WorkspaceID("ws-\($0)") })
        delivered.removeAll()
        feed.setViewport(scrolled)
        #expect(feed.armedRowCount == 30)
        #expect(delivered.last?.contains(where: { $0.id == WorkspaceID("ws-200") && $0.title == "Offscreen Tick" }) == true)

        // Clearing viewport virtualization re-arms every listed row.
        feed.setViewport(nil)
        #expect(feed.armedRowCount == count)
    }

    @Test func projectedGeometryPreservesStuckHeaderAccuracyAcrossDensities() {
        let groupID = GroupID("grp-1")
        let members = (0..<40).map { i in
            SidebarWorkspace(id: WorkspaceID("ws-\(i)"), machineID: MachineID("local"), title: "Workspace \(i)")
        }
        let group = SidebarGroup(id: groupID, name: "Group 1", workspaces: members)
        let section = SidebarSection(kind: .custom(SidebarCustomSection(id: "local", title: "Local")), nodes: [.group(group)])
        let compact = SidebarLayoutMetrics(
            topPadding: 4, bottomPadding: 8, sectionHeaderHeight: 22, sectionSpacing: 8,
            rowHeight: 26, rowHeightWithSubtitle: 40, rowSpacing: 1, emptySectionHeight: 24
        )
        let spacious = SidebarLayoutMetrics(
            topPadding: 10, bottomPadding: 16, sectionHeaderHeight: 28, sectionSpacing: 16,
            rowHeight: 36, rowHeightWithSubtitle: 54, rowSpacing: 4, emptySectionHeight: 32
        )
        let opts = SidebarLayoutOptions()
        var layout = SidebarLayout.make(sections: [section], metrics: compact, options: opts)
        let expected = SidebarLayout.make(sections: [section], metrics: spacious, options: opts)

        let adapter = SidebarGeometryAdapter()
        adapter.sync(layout: layout, metrics: compact, options: opts)
        #expect(adapter.applyMetrics(spacious, options: opts, to: &layout))

        for probeY in stride(from: CGFloat(60), to: expected.totalHeight - 20, by: 73) {
            let actualHit = layout.stuckHeader(at: probeY) { $0 }
            let expectedHit = expected.stuckHeader(at: probeY) { $0 }
            #expect(actualHit?.position == expectedHit?.position)
            if let a = actualHit, let e = expectedHit {
                #expect(abs(a.y - e.y) < 1e-6)
            }
        }
    }

    @Test func geometryAdapterMatchesLeadingBlockAndZeroRowSpacingDensities() {
        let workspaces = (0..<30).map { i in
            SidebarWorkspace(id: WorkspaceID("ws-\(i)"), machineID: MachineID("local"), title: "Workspace \(i)")
        }
        let blockSection = SidebarSection(kind: .custom(SidebarCustomSection(id: "pinned_doc", title: "Pinned")), nodes: [])
        let mainSection = SidebarSection(kind: .custom(SidebarCustomSection(id: "main", title: "Main")), nodes: workspaces.map { .workspace($0) })
        let zeroGap = SidebarLayoutMetrics(
            topPadding: 8, bottomPadding: 10, sectionHeaderHeight: 24, sectionSpacing: 12,
            rowHeight: 28, rowHeightWithSubtitle: 42, rowSpacing: 0, emptySectionHeight: 24
        )
        let spaced = SidebarLayoutMetrics(
            topPadding: 14, bottomPadding: 18, sectionHeaderHeight: 30, sectionSpacing: 20,
            rowHeight: 36, rowHeightWithSubtitle: 54, rowSpacing: 5, emptySectionHeight: 32
        )
        var opts = SidebarLayoutOptions()
        opts.blockHeights = ["pinned_doc": 72]

        var layout = SidebarLayout.make(sections: [blockSection, mainSection], metrics: zeroGap, options: opts)
        let expected = SidebarLayout.make(sections: [blockSection, mainSection], metrics: spaced, options: opts)

        #expect(layout.rows.first?.y == 0, "leading block must start at y == 0")
        let adapter = SidebarGeometryAdapter()
        adapter.sync(layout: layout, metrics: zeroGap, options: opts)
        #expect(adapter.applyMetrics(spaced, options: opts, to: &layout))
        #expect(abs(layout.totalHeight - expected.totalHeight) < 1e-6)

        for i in expected.rows.indices {
            let actual = adapter.resolvedRow(at: i, in: &layout)
            let exp = expected.rows[i]
            #expect(abs(actual.y - exp.y) < 1e-6, "row \(i) y mismatch: \(actual.y) vs \(exp.y)")
            #expect(abs(actual.height - exp.height) < 1e-6, "row \(i) height mismatch: \(actual.height) vs \(exp.height)")
        }
    }

    @Test func projectedLayoutViewportExcerptShownRowAndResizeStayConsistent() {
        let groupID = GroupID("grp-proj")
        let members = (0..<20).map { i in
            SidebarWorkspace(id: WorkspaceID("ws-\(i)"), machineID: MachineID("local"), title: "Row \(i)")
        }
        let group = SidebarGroup(id: groupID, name: "Group", workspaces: members)
        let section = SidebarSection(kind: .custom(SidebarCustomSection(id: "local", title: "Local")), nodes: [.group(group)])
        let compact = SidebarLayoutMetrics(
            topPadding: 4, bottomPadding: 8, sectionHeaderHeight: 22, sectionSpacing: 8,
            rowHeight: 26, rowHeightWithSubtitle: 40, rowSpacing: 1, emptySectionHeight: 24
        )
        let spacious = SidebarLayoutMetrics(
            topPadding: 10, bottomPadding: 16, sectionHeaderHeight: 28, sectionSpacing: 16,
            rowHeight: 36, rowHeightWithSubtitle: 54, rowSpacing: 4, emptySectionHeight: 32
        )
        let opts = SidebarLayoutOptions()
        var layout = SidebarLayout.make(sections: [section], metrics: compact, options: opts)
        let expected = SidebarLayout.make(sections: [section], metrics: spacious, options: opts)

        let adapter = SidebarGeometryAdapter()
        adapter.sync(layout: layout, metrics: compact, options: opts)
        #expect(adapter.applyMetrics(spacious, options: opts, to: &layout))

        // Viewport rows & excerpt & shownRow must read projected coordinates, never stale compact ones.
        let vpRows = SidebarLayoutViewportRows(layout: layout)
        let pos10 = vpRows.viewportRow(at: 10)
        #expect(abs(pos10.start - expected.rows[10].y) < 1e-6)
        #expect(abs(pos10.length - expected.rows[10].height) < 1e-6)
        let inBand = vpRows.viewportPositions(endingAfter: expected.rows[5].y, startingBefore: expected.rows[12].maxY)
        #expect(inBand.contains(10))

        let excerpt = layout.excerpt([expected.rows[10].key], group: groupID)
        let ex10 = excerpt.row(for: expected.rows[10].key)
        #expect(abs((ex10?.y ?? -1) - expected.rows[10].y) < 1e-6)

        let shown = SidebarGroupBand.shownRow(at: expected.rows[10].y + 1, in: layout, hidden: [])
        #expect(shown?.key == expected.rows[10].key)

        // Resizing a row materializes projected geometry so adapter can never revert it to stale pre-resize geometry.
        let resizedHeight: CGFloat = 68
        let targetIdx = 10
        layout.resizeRow(at: targetIdx, to: resizedHeight, content: layout.rows[targetIdx].content ?? WorkspaceRowContent())
        #expect(layout.projectedGeometry == nil)
        let afterResize = adapter.resolvedRow(at: targetIdx, in: &layout)
        #expect(abs(afterResize.height - resizedHeight) < 1e-6)
    }

    @Test func rowContentCacheInvalidatesOnDecorationAndDirectMutation() {
        let cache = RowContentCache()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        var ws = SidebarWorkspace(id: WorkspaceID("ws-dec"), machineID: MachineID("local"), title: "Alpha")
        ws.contentVersion = .init(42)

        func fetch(_ row: SidebarWorkspace) -> WorkspaceRowContent {
            cache.content(RowContentCache.Key(
                workspace: row, machine: nil, asTabs: false, preferences: WorkspaceRowPreferences(), expanded: false, now: baseDate, relative: false
            )) {
                WorkspaceRowContent(detail: row.title, badge: row.status)
            }
        }

        let initial = fetch(ws)
        #expect(initial.detail == "Alpha")
        #expect(initial.badge == nil)
        #expect(cache.makes == 1)

        // Unchanged row hits fast cache.
        _ = fetch(ws)
        #expect(cache.makes == 1)

        // Decorating must invalidate fast cache and return decorated status.
        let decorated = ws.decorated(SidebarRowDecoration(badge: "Deployed"))
        let afterDecorate = fetch(decorated)
        #expect(afterDecorate.badge == "Deployed")
        #expect(cache.makes == 2)

        // Direct mutation of a field must clear contentVersion and never serve stale content.
        var mutated = decorated
        mutated.title = "Beta"
        #expect(mutated.contentVersion.value == 0)
        let afterMutate = fetch(mutated)
        #expect(afterMutate.detail == "Beta")
        #expect(cache.makes == 3)
    }

    @Test func offscreenPushUpdatesDeliverWithoutArmingOffscreenRows() async {
        let count = 150
        let models = (0..<count).map { FakeRowModel(id: WorkspaceID("ws-\($0)"), title: "WS \($0)") }
        var delivered: [[SidebarWorkspace]] = []
        let feed = SidebarRowFeed()
        feed.onChange = { delivered.append($0) }

        let visible: Set<WorkspaceID> = Set((0..<20).map { WorkspaceID("ws-\($0)") })
        feed.setViewport(visible)
        feed.beginPass(inputs: 1)
        let nodes = models.map { m in
            SidebarNode.workspace(feed.row(m.id, machine: MachineID("local")) {
                SidebarWorkspace(id: m.id, machineID: MachineID("local"), title: m.title)
            })
        }
        _ = feed.fill([SidebarSection(kind: .custom(SidebarCustomSection(id: "local", title: "Local")), nodes: nodes)])
        #expect(feed.armedRowCount == 20)

        // Push-up delta for an off-screen row remaps it once and delivers to `onChange` WITHOUT arming it.
        delivered.removeAll()
        models[120].title = "Needs You Offscreen"
        feed.markOffscreenChanged([WorkspaceID("ws-120")])
        await Task.yield()
        await Task.yield()
        #expect(feed.armedRowCount == 20, "off-screen push remap must keep armedRowCount strictly at visible count")
        #expect(delivered.last?.contains(where: { $0.id == WorkspaceID("ws-120") && $0.title == "Needs You Offscreen" }) == true)
    }
}
