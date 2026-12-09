import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

@MainActor @Suite struct SidebarGeometryAdapterTests {
    private static let compact = SidebarLayoutMetrics(
        topPadding: 4, bottomPadding: 8, sectionHeaderHeight: 22, sectionSpacing: 8,
        rowHeight: 26, rowHeightWithSubtitle: 40, rowSpacing: 1, emptySectionHeight: 24
    )

    private static let spacious = SidebarLayoutMetrics(
        topPadding: 10, bottomPadding: 16, sectionHeaderHeight: 28, sectionSpacing: 16,
        rowHeight: 36, rowHeightWithSubtitle: 54, rowSpacing: 4, emptySectionHeight: 32
    )

    private static func makeWS(_ id: String, title: String? = nil, folder: String? = nil,
                               taskStatus: SidebarTaskStatus? = nil, archived: Bool = false,
                               activity: Date? = nil, statusLines: Int = 0, progress: Bool = false) -> SidebarWorkspace {
        var ws = SidebarWorkspace(id: WorkspaceID(id), machineID: .local, title: title ?? id)
        ws.folder = folder
        ws.taskStatus = taskStatus
        ws.isArchived = archived
        ws.lastActivity = activity
        if statusLines > 0 {
            let entries = (0..<statusLines).map { SidebarWorkspaceStatus.Entry(key: "k\($0)", text: "Line \($0)") }
            ws.reported = SidebarWorkspaceStatus(entries: entries, progressLabel: progress ? "50%" : nil)
        }
        if progress { ws.progress = SidebarProgress(value: 0.5) }
        return ws
    }

    private static func verifyExactReprojection(
        sections: [SidebarSection], from m1: SidebarLayoutMetrics, to m2: SidebarLayoutMetrics,
        options opts: SidebarLayoutOptions, clearRowGaps: Bool = false, label: String
    ) {
        var layout = SidebarLayout.make(sections: sections, metrics: m1, options: opts)
        let expected = SidebarLayout.make(sections: sections, metrics: m2, options: opts)
        if clearRowGaps { layout.rowGaps = [] }

        let adapter = SidebarGeometryAdapter()
        adapter.sync(layout: layout, metrics: m1, options: opts)
        #expect(adapter.applyMetrics(m2, options: opts, to: &layout), "\(label): applyMetrics failed")
        #expect(layout == expected, "\(label): projected != make()")
        #expect(layout.hashValue == expected.hashValue, "\(label): hash mismatch")
        #expect(abs(layout.totalHeight - expected.totalHeight) < 1e-6, "\(label): totalHeight mismatch")

        for i in expected.rows.indices {
            let actual = adapter.resolvedRow(at: i, in: layout)
            let exp = expected.rows[i]
            #expect(actual == exp, "\(label): row \(i) mismatch (\(actual.y),\(actual.height)) vs (\(exp.y),\(exp.height))")
        }
        var materialized = layout
        materialized.materializeProjectedGeometry()
        #expect(materialized == expected, "\(label): materialized != make()")
        #expect(materialized == layout, "\(label): materialized != projected")
    }

    @Test func geometryAdapterMatchesSidebarLayoutMakeAndDoesNotMutateRowsOnRead() {
        let workspaces = (0..<200).map { Self.makeWS("ws-\($0)", title: "Workspace \($0)") }
        let section = SidebarSection(kind: .custom(SidebarCustomSection(id: "local", title: "Workspaces")), nodes: workspaces.map { .workspace($0) })
        let opts = SidebarLayoutOptions()
        var layout = SidebarLayout.make(sections: [section], metrics: Self.compact, options: opts)
        let expectedSpacious = SidebarLayout.make(sections: [section], metrics: Self.spacious, options: opts)
        let originalCompactY = layout.rows[52].y

        let adapter = SidebarGeometryAdapter()
        adapter.sync(layout: layout, metrics: Self.compact, options: opts)
        #expect(adapter.applyMetrics(Self.spacious, options: opts, to: &layout))
        #expect(layout == expectedSpacious)

        for i in stride(from: 0, to: expectedSpacious.rows.count, by: 13) {
            let expected = expectedSpacious.rows[i]
            let resolved = adapter.resolvedRow(at: i, in: layout)
            #expect(resolved == expected)
            #expect(layout.row(at: expected.y + expected.height * 0.5)?.key == expected.key)
            #expect(adapter.row(atY: expected.y + expected.height * 0.5, in: layout)?.key == expected.key)
        }
        // Non-mutating scroll read must never stamp raw `layout.rows` (no CoW/didSet churn).
        #expect(layout.rows[52].y == originalCompactY)
    }

    @Test func projectedGeometryMaterializesCleanlyBeforeLayoutHandleSplice() {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        var nodes: [SidebarNode] = (0..<80).map { .workspace(Self.makeWS("ws-\($0)", title: "WS \($0)")) }
        let group = SidebarGroup(
            id: GroupID("grp-handle"), name: "Group", color: .green,
            workspaces: (0..<4).map { Self.makeWS("g-\($0)", title: "G \($0)") }
        )
        nodes.insert(.group(group), at: 10)
        let opts = SidebarLayoutOptions()
        var layout = SidebarLayout.make(sections: [SidebarSection(kind: .machine(machine), nodes: nodes)], metrics: Self.compact, options: opts)

        let seededWS = Self.makeWS("ws-seed", title: "Seeded")
        nodes.insert(.workspace(seededWS), at: 3)
        let seedInsertion = SidebarRowInsertion(from: 0, to: 1, content: 0, section: SidebarSection(kind: .machine(machine), nodes: nodes), node: 3)
        let didSeed = layout.insertLoose(seedInsertion, metrics: Self.compact, options: opts)
        #expect(didSeed)
        #expect(layout.token != 0)

        let adapter = SidebarGeometryAdapter()
        adapter.sync(layout: layout, metrics: Self.compact, options: opts)
        #expect(adapter.applyMetrics(Self.spacious, options: opts, to: &layout))
        #expect(layout.projectedGeometry != nil && layout.token == 0)

        let insertedWS = Self.makeWS("ws-after-density", title: "After Density")
        nodes.insert(.workspace(insertedWS), at: 25)
        let postInsert = SidebarRowInsertion(from: 1, to: 2, content: 0, section: SidebarSection(kind: .machine(machine), nodes: nodes), node: 25)
        let didPostInsert = layout.insertLoose(postInsert, metrics: Self.spacious, options: opts)
        #expect(didPostInsert)
        #expect(layout.projectedGeometry == nil && layout.token != 0)
        #expect(layout == SidebarLayout.make(sections: [SidebarSection(kind: .machine(machine), nodes: nodes)], metrics: Self.spacious, options: opts))

        adapter.sync(layout: layout, metrics: Self.spacious, options: opts)
        #expect(adapter.applyMetrics(Self.compact, options: opts, to: &layout))
        guard case let .workspace(removedWS) = nodes[25] else { Issue.record("missing workspace"); return }
        nodes.remove(at: 25)
        let removal = SidebarRowRemoval(from: 2, to: 3, content: 0, section: SidebarSection(kind: .machine(machine), nodes: nodes), node: 25, workspace: removedWS, insertion: nil)
        let didRemove = layout.removeLoose(removal, metrics: Self.compact, options: opts)
        #expect(didRemove)
        #expect(layout == SidebarLayout.make(sections: [SidebarSection(kind: .machine(machine), nodes: nodes)], metrics: Self.compact, options: opts))

        adapter.sync(layout: layout, metrics: Self.compact, options: opts)
        #expect(adapter.applyMetrics(Self.spacious, options: opts, to: &layout))
        let sectionBeforeFold = SidebarSection(kind: .machine(machine), nodes: nodes)
        let didFold = layout.fold(group, collapsed: true, in: sectionBeforeFold, metrics: Self.spacious, options: opts)
        #expect(didFold)
        var foldedGroup = group
        foldedGroup.isCollapsed = true
        nodes[11] = .group(foldedGroup)
        #expect(layout == SidebarLayout.make(sections: [SidebarSection(kind: .machine(machine), nodes: nodes)], metrics: Self.spacious, options: opts))
    }

    @Test func multiSectionEmptyRangeSpliceTransfersSectionSpacing() {
        let machineA = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let machineB = SidebarMachine(id: MachineID("ssh-b"), name: "Remote", kind: .ssh)
        var collapsedGroup = SidebarGroup(
            id: GroupID("grp-tail"), name: "Tail Group", color: .blue,
            workspaces: [Self.makeWS("gm-0"), Self.makeWS("gm-1"), Self.makeWS("gm-2")]
        )
        collapsedGroup.isCollapsed = true
        var secANodes: [SidebarNode] = [.workspace(Self.makeWS("a-0")), .group(collapsedGroup)]
        var secBNodes: [SidebarNode] = [
            .workspace(SidebarWorkspace(id: WorkspaceID("b-0"), machineID: machineB.id, title: "B 0")),
            .workspace(SidebarWorkspace(id: WorkspaceID("b-1"), machineID: machineB.id, title: "B 1")),
        ]
        let makeSections = {
            [
                SidebarSection(kind: .machine(machineA), nodes: secANodes),
                SidebarSection(kind: .machine(machineB), nodes: secBNodes),
            ]
        }
        let opts = SidebarLayoutOptions()
        var layout = SidebarLayout.make(sections: makeSections(), metrics: Self.compact, options: opts)

        // 1. Expand collapsed group at the very end of section A (empty-range splice before section B).
        let didExpand = layout.fold(collapsedGroup, collapsed: false, in: SidebarSection(kind: .machine(machineA), nodes: secANodes), metrics: Self.compact, options: opts)
        #expect(didExpand)
        collapsedGroup.isCollapsed = false
        secANodes[1] = .group(collapsedGroup)
        let adapter = SidebarGeometryAdapter()
        adapter.sync(layout: layout, metrics: Self.compact, options: opts)
        #expect(adapter.applyMetrics(Self.spacious, options: opts, to: &layout))
        #expect(layout == SidebarLayout.make(sections: makeSections(), metrics: Self.spacious, options: opts))

        // 2. insertLoose at the very end of section A (after a trailing loose row, right before section B).
        var looseA: [SidebarNode] = [.workspace(Self.makeWS("la-0")), .workspace(Self.makeWS("la-1"))]
        let makeLooseSections = {
            [
                SidebarSection(kind: .machine(machineA), nodes: looseA),
                SidebarSection(kind: .machine(machineB), nodes: secBNodes),
            ]
        }
        var looseLayout = SidebarLayout.make(sections: makeLooseSections(), metrics: Self.compact, options: opts)
        let tailWS = Self.makeWS("la-tail")
        looseA.append(.workspace(tailWS))
        let tailInsert = SidebarRowInsertion(from: 0, to: 1, content: 0, section: SidebarSection(kind: .machine(machineA), nodes: looseA), node: looseA.count - 1)
        let didTailInsert = looseLayout.insertLoose(tailInsert, metrics: Self.compact, options: opts)
        #expect(didTailInsert)
        let looseAdapter = SidebarGeometryAdapter()
        looseAdapter.sync(layout: looseLayout, metrics: Self.compact, options: opts)
        #expect(looseAdapter.applyMetrics(Self.spacious, options: opts, to: &looseLayout))
        #expect(looseLayout == SidebarLayout.make(sections: makeLooseSections(), metrics: Self.spacious, options: opts))

        // 3. insertLoose at node 0 of section B (must leave section gap on section A's last row, not move it).
        let headB = SidebarWorkspace(id: WorkspaceID("b-head"), machineID: machineB.id, title: "B Head")
        secBNodes.insert(.workspace(headB), at: 0)
        let headInsert = SidebarRowInsertion(from: 1, to: 2, content: 0, section: SidebarSection(kind: .machine(machineB), nodes: secBNodes), node: 0)
        let didHeadInsert = looseLayout.insertLoose(headInsert, metrics: Self.spacious, options: opts)
        #expect(didHeadInsert)
        looseAdapter.sync(layout: looseLayout, metrics: Self.spacious, options: opts)
        #expect(looseAdapter.applyMetrics(Self.compact, options: opts, to: &looseLayout))
        #expect(looseLayout == SidebarLayout.make(sections: makeLooseSections(), metrics: Self.compact, options: opts))

        // 4. Empty-range splice at boundary between two headerless custom sections (inserting at start of section B leaves gap on A).
        let headRowB = SidebarRow(key: .workspace(WorkspaceID("cb-head")), y: 0, height: Self.compact.rowHeight, section: .custom("cb"), group: nil, siblingIndex: 0, parentIndex: nil, isLastInGroup: false, isCollapsed: false, childCount: 0, groupColor: nil)
        var customLayout = SidebarLayout.make(sections: [
            SidebarSection(kind: .custom(SidebarCustomSection(id: "ca", title: "CA")), nodes: [.workspace(Self.makeWS("ca-0"))]),
            SidebarSection(kind: .custom(SidebarCustomSection(id: "cb", title: "CB")), nodes: [.workspace(Self.makeWS("cb-0"))]),
        ], metrics: Self.compact, options: opts)
        #expect(customLayout.rowGaps == [3, 1])
        customLayout.replaceRows(1..<1, with: [headRowB], shiftingFollowingBy: Self.compact.rowHeight + Self.compact.rowSpacing)
        #expect(customLayout.rowGaps == [3, 1, 1], "inserting at start of section B must keep section gap on section A")

        // 5. Section-emptying removal of last section clears trailing sectionGap bit so bottom height stays exact.
        var twoSec = SidebarLayout.make(sections: [
            SidebarSection(kind: .machine(machineA), nodes: [.workspace(Self.makeWS("s1"))]),
            SidebarSection(kind: .custom(SidebarCustomSection(id: "s2", title: "S2")), nodes: [.workspace(Self.makeWS("s2w"))]),
        ], metrics: Self.compact, options: opts)
        let s2Start = twoSec.rows.firstIndex { $0.section == .custom("s2") }!
        let dy = -(twoSec.totalHeight - Self.compact.bottomPadding - (twoSec.rows[s2Start - 1].maxY + Self.compact.rowSpacing))
        twoSec.replaceRows(s2Start..<twoSec.rows.count, with: [], shiftingFollowingBy: dy)
        #expect((twoSec.rowGaps.last ?? 0) & 2 == 0)
        let oneSecExpected = SidebarLayout.make(sections: [
            SidebarSection(kind: .machine(machineA), nodes: [.workspace(Self.makeWS("s1"))]),
        ], metrics: Self.spacious, options: opts)
        let a2 = SidebarGeometryAdapter()
        a2.sync(layout: twoSec, metrics: Self.compact, options: opts)
        #expect(a2.applyMetrics(Self.spacious, options: opts, to: &twoSec))
        #expect(twoSec == oneSecExpected)
    }

    @Test func parityAcrossBandRunsRecentsStatusFolderSoleMemberDoneShowMoreArchive() {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)

        // 1. SidebarBandRuns later runs (both rowGaps and empty-rowGaps trailing .block fallback).
        let runGroup = SidebarGroup(id: GroupID("g-run"), name: "Band Group", workspaces: [Self.makeWS("rg-0"), Self.makeWS("rg-1")])
        let bandSec = SidebarSection(kind: .custom(SidebarCustomSection(id: "sec_band", title: "Pinned")), nodes: [.group(runGroup)])
        var runOpts = SidebarLayoutOptions()
        let runKey = "sec_band|after:g-run"
        runOpts.blockHeights = ["sec_band": 48, runKey: 36]
        runOpts.blockRuns = ["sec_band": [runKey]]
        Self.verifyExactReprojection(sections: [bandSec], from: Self.compact, to: Self.spacious, options: runOpts, label: "bandRuns")
        Self.verifyExactReprojection(sections: [bandSec], from: Self.compact, to: Self.spacious, options: runOpts, clearRowGaps: true, label: "bandRunsFallback")

        // 2. drawsRecents with leading block + loose-only machine + trailing custom section (placeRecents resets afterBlock).
        let leadingBlock = SidebarSection(kind: .custom(SidebarCustomSection(id: "top_doc", title: "Top")), nodes: [])
        let looseMachine = SidebarSection(kind: .machine(machine), nodes: [
            .workspace(Self.makeWS("rec-0", activity: Date(timeIntervalSince1970: 200))),
            .workspace(Self.makeWS("rec-1", activity: Date(timeIntervalSince1970: 100))),
        ])
        let trailingCustom = SidebarSection(kind: .custom(SidebarCustomSection(id: "tail_doc", title: "Tail")), nodes: [.workspace(Self.makeWS("tail-0"))])
        var recentsOpts = SidebarLayoutOptions()
        recentsOpts.grouping.by = .recents
        recentsOpts.blockHeights = ["top_doc": 52]
        Self.verifyExactReprojection(sections: [leadingBlock, looseMachine, trailingCustom], from: Self.compact, to: Self.spacious, options: recentsOpts, label: "recentsTrailing")

        // 3. Group by Status (with a collapsed status section).
        let statusSection = SidebarSection(kind: .machine(machine), nodes: [
            .workspace(Self.makeWS("st-0", statusLines: 2, progress: true)),
            .workspace(Self.makeWS("st-1", taskStatus: .done)),
            .workspace(Self.makeWS("st-2")),
        ])
        var statusOpts = SidebarLayoutOptions()
        statusOpts.grouping.setByStatus(true)
        statusOpts.grouping.collapsed = [.idle]
        Self.verifyExactReprojection(sections: [statusSection], from: Self.compact, to: Self.spacious, options: statusOpts, label: "groupByStatus")

        // 4. Group by Folder (multiple folders + folderless).
        let folderSection = SidebarSection(kind: .machine(machine), nodes: [
            .workspace(Self.makeWS("f-0", folder: "~/src/a")),
            .workspace(Self.makeWS("f-1", folder: "~/src/b")),
            .workspace(Self.makeWS("f-2", folder: nil)),
        ])
        var folderOpts = SidebarLayoutOptions()
        folderOpts.grouping.by = .folder
        Self.verifyExactReprojection(sections: [folderSection], from: Self.compact, to: Self.spacious, options: folderOpts, label: "groupByFolder")

        // 5. Sole-member group, Done fold, Show More, and Archive section.
        let soleGroup = SidebarGroup(id: GroupID("grp-sole"), name: "Solo", workspaces: [Self.makeWS("solo-ws", title: "Solo")])
        let richNodes: [SidebarNode] = [
            .group(soleGroup),
            .workspace(Self.makeWS("live-0", statusLines: 1, progress: true)),
            .workspace(Self.makeWS("live-1")),
            .workspace(Self.makeWS("live-2")),
            .workspace(Self.makeWS("live-3")),
            .workspace(Self.makeWS("done-0", taskStatus: .done)),
            .workspace(Self.makeWS("done-1", taskStatus: .done)),
            .workspace(Self.makeWS("arch-0", archived: true)),
        ]
        var richOpts = SidebarLayoutOptions()
        richOpts.foldsDone = true
        richOpts.rowLimit = 2
        richOpts.archiveSection = true
        Self.verifyExactReprojection(sections: [SidebarSection(kind: .machine(machine), nodes: richNodes)], from: Self.compact, to: Self.spacious, options: richOpts, label: "soleDoneShowMoreArchive")
    }

    @Test func nonDyadicFractionalMetricsEqualityHashAndMaterializeParity() {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        var fractional = SidebarLayoutMetrics(
            topPadding: 6.1, bottomPadding: 12.3, sectionHeaderHeight: 23.3, sectionSpacing: 11.7,
            rowHeight: 29.3, rowHeightWithSubtitle: 43.7, rowSpacing: 2.1, emptySectionHeight: 27.9
        )
        fractional.statusLineHeight = 13.7
        fractional.progressBarHeight = 7.1
        fractional.statusBottomPadding = 4.3

        let nodes: [SidebarNode] = (0..<180).map { i in
            .workspace(Self.makeWS("frac-\(i)", statusLines: i % 3, progress: i % 5 == 0))
        }
        let sections = [
            SidebarSection(kind: .machine(machine), nodes: Array(nodes[0..<90])),
            SidebarSection(kind: .custom(SidebarCustomSection(id: "sec-2", title: "More")), nodes: Array(nodes[90..<180])),
        ]
        let opts = SidebarLayoutOptions()
        var projected = SidebarLayout.make(sections: sections, metrics: Self.compact, options: opts)
        let fresh = SidebarLayout.make(sections: sections, metrics: fractional, options: opts)

        let adapter = SidebarGeometryAdapter()
        adapter.sync(layout: projected, metrics: Self.compact, options: opts)
        #expect(adapter.applyMetrics(fractional, options: opts, to: &projected))

        var materialized = projected
        materialized.materializeProjectedGeometry()
        #expect(projected == materialized, "projected and materialized must agree bit-for-bit under non-dyadic metrics")
        #expect(projected.hashValue == materialized.hashValue, "projected and materialized hashes must agree")
        #expect(abs(projected.totalHeight - fresh.totalHeight) < 1e-9)

        for i in fresh.rows.indices {
            let p = projected.resolvedRow(at: i)
            let m = materialized.rows[i]
            let f = fresh.rows[i]
            #expect(p == m, "row \(i) projected vs materialized bit mismatch")
            #expect(p.height == f.height, "row \(i) height bit mismatch vs make()")
            #expect(abs(p.y - f.y) < 1e-9, "row \(i) y drift vs make()")
        }
    }

    @Test func projectedRunTopsEmptyAreaGroupRowStuckHeaderAndExcerptUseProjectedFrames() {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let soleID = GroupID("grp-sole")
        let soleGroup = SidebarGroup(id: soleID, name: "Solo", workspaces: [Self.makeWS("solo-ws", title: "Solo")])
        let openID = GroupID("grp-open")
        let openGroup = SidebarGroup(id: openID, name: "Open", workspaces: (0..<25).map { Self.makeWS("m-\($0)") })
        let fullSection = SidebarSection(kind: .machine(machine), nodes: [.group(soleGroup), .group(openGroup)])
        let partialSection = SidebarSection(kind: .machine(machine), nodes: [.group(soleGroup)])
        let opts = SidebarLayoutOptions()

        var projected = SidebarLayout.make(sections: [fullSection], metrics: Self.compact, options: opts)
        let expected = SidebarLayout.make(sections: [fullSection], metrics: Self.spacious, options: opts)
        let partial = SidebarLayout.make(sections: [partialSection], metrics: Self.spacious, options: opts)

        let adapter = SidebarGeometryAdapter()
        adapter.sync(layout: projected, metrics: Self.compact, options: opts)
        #expect(adapter.applyMetrics(Self.spacious, options: opts, to: &projected))
        #expect(projected.projectedGeometry != nil)

        // Sole-member groupRow resolves projected y/height.
        #expect(projected.groupRow(soleID) == expected.groupRow(soleID))

        // SidebarRowTransition.runTops uses projected y.
        let actualTops = SidebarRowTransition.runTops(of: projected, missingFrom: partial)
        let expectedTops = SidebarRowTransition.runTops(of: expected, missingFrom: partial)
        #expect(actualTops == expectedTops)

        // emptyAreaTarget below the last row uses projected above.maxY (not stale compact maxY).
        let lastRow = expected.rows.last!
        let probeInsideGroupGap = lastRow.maxY + Self.spacious.rowSpacing * 0.5
        let probeBelowGroupGap = lastRow.maxY + Self.spacious.rowSpacing + 12
        #expect(projected.emptyAreaTarget(at: probeInsideGroupGap, metrics: Self.spacious)
            == expected.emptyAreaTarget(at: probeInsideGroupGap, metrics: Self.spacious))
        #expect(projected.emptyAreaTarget(at: probeBelowGroupGap, metrics: Self.spacious)
            == expected.emptyAreaTarget(at: probeBelowGroupGap, metrics: Self.spacious))

        // Stuck header, viewport rows, excerpt, and shownRow all agree with expected.
        for probeY in stride(from: CGFloat(60), to: expected.totalHeight - 20, by: 73) {
            let a = projected.stuckHeader(at: probeY) { $0 }
            let e = expected.stuckHeader(at: probeY) { $0 }
            #expect(a?.position == e?.position)
            if let a, let e { #expect(abs(a.y - e.y) < 1e-6) }
        }
        let vpRows = SidebarLayoutViewportRows(layout: projected)
        let row10 = expected.rows[10]
        #expect(abs(vpRows.viewportRow(at: 10).start - row10.y) < 1e-6)
        #expect(vpRows.viewportPositions(endingAfter: expected.rows[5].y, startingBefore: expected.rows[12].maxY).contains(10))
        #expect(abs((projected.excerpt([row10.key], group: openID).row(for: row10.key)?.y ?? -1) - row10.y) < 1e-6)
        #expect(SidebarGroupBand.shownRow(at: row10.y + 1, in: projected, hidden: [])?.key == row10.key)
    }
}
