import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileShell

#if DEBUG
/// The list bench's rows are the shared fixture's, as a Mac publishes them (every bench compares the same rows),
/// and its frame numbers are the record's definitions.
@Suite struct WorkspacesListBenchTests {
    @Test func fixtureRowsKeepOrderPinsGroupsAndStatus() {
        let fixture = ListFixture.make(count: 500)
        let rows = ListBenchRows.workspaces(fixture, now: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(rows.count == 500)
        #expect(rows.map(\.sidebarIndex) == Array(0..<500).map(Optional.init))
        #expect(rows.allSatisfy { $0.macID == ListBenchRows.macID && $0.id.hasPrefix(ListBenchRows.idPrefix) })
        let pinned = rows.filter(\.isPinned)
        #expect(pinned.count == fixture.workspaces.filter(\.pinned).count)
        #expect(pinned.compactMap(\.pinIndex) == Array(0..<pinned.count))
        for (row, source) in zip(rows, fixture.workspaces) {
            #expect(row.title == source.title)
            #expect(row.group?.id == source.groupID.map { ListBenchRows.idPrefix + $0 })
            #expect(row.isWorking == (source.status == .working))
            #expect(row.needsAttention == (source.status == .needsYou))
            #expect(row.tabs.first?.agentStatus == (source.status == .working ? .working : source.status == .needsYou ? .waiting : nil))
        }
        let collapsed = Set(fixture.groups.filter(\.collapsed).map { ListBenchRows.idPrefix + $0.id })
        #expect(rows.compactMap(\.group).allSatisfy { $0.isCollapsed == collapsed.contains($0.id) })
    }

    /// At n500 the screen's top is all Needs You and Pinned rows: the parts phase takes the first idle row the list
    /// shows and scrolls it in, never one in a folded group, and keeps an idle row already on screen.
    @Test func thePartsPhaseFindsAnIdleRowOffScreen() throws {
        let rows = ListBenchRows.workspaces(ListFixture.make(count: 500), now: Date(timeIntervalSince1970: 1_800_000_000))
        func idle(_ ws: Workspace) -> Bool { !ws.isWorking && !ws.needsAttention && !ws.hasUnread && !ws.isPinnedAnywhere }
        let busy = rows.filter { !idle($0) }.prefix(8).map { $0 }
        var asked: [String] = []
        let id = try #require(ListBenchRows.partsRow(onScreen: busy, order: rows, scroll: { asked.append($0); return true }))
        let row = try #require(rows.first { $0.id == id })
        #expect(idle(row) && row.group?.isCollapsed != true)
        #expect(asked == [id])
        // A row the list does not have (its scroll says false) is passed over.
        let next = ListBenchRows.partsRow(onScreen: busy, order: rows, scroll: { $0 != id })
        #expect(next != nil && next != id)
        // An idle row on screen is the one, with no scroll.
        asked = []
        #expect(ListBenchRows.partsRow(onScreen: busy + [row], order: rows, scroll: { asked.append($0); return true }) == id)
        #expect(asked.isEmpty)
        #expect(ListBenchRows.partsRow(onScreen: busy, order: busy, scroll: { _ in true }) == nil)
    }

    @Test func updateScriptChangesTheRowItNames() {
        let fixture = ListFixture.make(count: 50)
        var rows = Dictionary(uniqueKeysWithValues: ListBenchRows.workspaces(fixture, now: Date()).map { ($0.id, $0) })
        var script = ListUpdateScript(fixture: fixture)
        for change in script.tick(0) {
            let id = ListBenchRows.id(of: change)
            guard var row = rows[id] else {
                Issue.record("no row \(id)")
                continue
            }
            ListBenchRows.apply(change, to: &row, now: Date())
            switch change {
            case let .title(_, title): #expect(row.title == title)
            case let .detail(_, detail): #expect(row.branch == detail && row.tabs.first?.title == detail)
            case let .status(_, status): #expect(row.isWorking == (status == .working) && row.needsAttention == (status == .needsYou))
            case let .unread(_, count): #expect(row.hasUnread == (count > 0 || row.needsAttention))
            }
            rows[id] = row
        }
    }

    @Test func addedRowsComeFirstInTheMacsOrder() {
        let added = (0..<3).map { ListBenchRows.added($0, now: Date()) }
        #expect(added.map(\.sidebarIndex) == [-1, -2, -3])
        #expect(Set(added.map(\.id)).count == 3)
    }

    @Test func frameStatsCountHitchesAndPercentiles() {
        let refresh = 1000.0 / 120
        let intervals = Array(repeating: refresh, count: 98) + [refresh * 2, refresh * 4]
        let cpu = Array(repeating: 2.0, count: 99) + [12.0]
        let stats = ListBenchFrameStats(intervals: intervals, cpu: cpu, refresh: refresh)
        #expect(stats.frames == 100)
        #expect(stats.hitches == 2)
        #expect(abs(stats.p50 - refresh) < 0.001)
        #expect(abs(stats.max - refresh * 4) < 0.001)
        #expect(stats.over8 == 2)
        #expect(stats.over16 == 1)
        #expect(stats.cpuMax == 12)
        #expect(stats.cpuOver8 == 1)
        #expect(stats.cpuP99 == 2)
        var record = ListBenchRecord(platform: "ios", renderer: "old", fixture: "n50", appearance: "dark", phase: "fling")
        stats.fill(&record)
        #expect(record.hitches == 2 && record.mainCpuMax == 12 && record.line.hasPrefix("LISTBENCH {"))
    }
}
#endif
