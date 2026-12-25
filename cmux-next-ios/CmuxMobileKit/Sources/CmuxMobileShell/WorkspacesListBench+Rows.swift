// DEBUG and Demo builds only: the list bench's rows and statistics (WorkspacesListBench).
#if DEBUG
import CmuxMetalListCore
import CmuxMobileModel
import Foundation

/// The shared list fixture (`ListFixture`, the same rows the Mac sidebar bench and the Metal views load) as the
/// workspaces one Mac publishes to this phone: what `WorkspaceSync` hands `AppStore.replaceWorkspaces` after it
/// parsed a tree, with the fields the Workspaces row draws.
///
/// - Pinned rows are the Mac's Pinned band (`isPinned`, `pinIndex`); groups are its personal sidebar groups
///   (`MacWorkspaceGroup`, folded as the fixture says); every row has its place in the Mac's order (`sidebarIndex`).
/// - Status: `working` is an agent tab at work (spinner), `needsYou` an agent asking permission (the Needs You
///   section), `done` and `failed` the Mac's unread flag (the row's Done dot: the phone has no failed state), and an
///   unread count is the unread dot (the phone draws no count).
/// - The second line: the agent's task while it works or waits, else the branch: both are the fixture's `detail`.
enum ListBenchRows {
    /// The mock team's Mac (MockData), linked and online in a mock launch.
    static let macID = "mac-studio"
    static let idPrefix = "lb-"
    static let colors = ["red", "orange", "yellow", "green", "blue", "purple", "pink", "brown"]

    static func workspaceID(_ fixtureID: String) -> String { idPrefix + fixtureID }

    static func groups(_ fixture: ListFixture, firstMember: [String: Int] = [:]) -> [String: MacWorkspaceGroup] {
        var out: [String: MacWorkspaceGroup] = [:]
        for (index, group) in fixture.groups.enumerated() {
            out[group.id] = MacWorkspaceGroup(id: idPrefix + group.id, name: group.name, color: colors[group.tint % colors.count],
                                              isCollapsed: group.collapsed, index: index, topIndex: firstMember[group.id])
        }
        return out
    }

    /// The fixture's rows in its order (pins, groups, loose), as the Mac lists them.
    static func workspaces(_ fixture: ListFixture, now: Date) -> [Workspace] {
        var firstMember: [String: Int] = [:]
        for (index, row) in fixture.workspaces.enumerated() {
            if let group = row.groupID, firstMember[group] == nil { firstMember[group] = index }
        }
        let groups = groups(fixture, firstMember: firstMember)
        var pins = 0
        return fixture.workspaces.enumerated().map { index, row in
            var ws = workspace(row, index: index, now: now)
            ws.group = row.groupID.flatMap { groups[$0] }
            if row.pinned {
                ws.isPinned = true
                ws.pinIndex = pins
                pins += 1
            }
            return ws
        }
    }

    static func workspace(_ row: ListFixture.Workspace, index: Int, now: Date) -> Workspace {
        let id = workspaceID(row.id)
        let project = row.groupID.map { "project-\($0)" } ?? "cmux"
        var ws = Workspace(
            id: id, macID: macID, title: row.title, directory: "~/Development/\(project)", branch: row.detail,
            tabs: [WorkspaceTab(id: "\(id)-agent", kind: .agent, title: row.detail, harness: index % 2 == 0 ? "codex" : "claude"),
                   WorkspaceTab(id: "\(id)-term", kind: .terminal, title: "zsh", subtitle: "~/Development/\(project)")],
            // Minutes apart, newest first, so every row shows a time.
            lastActivityAt: now.addingTimeInterval(-Double(index) * 60), icon: row.symbol)
        ws.activeTabID = "\(id)-agent"
        ws.sidebarIndex = index
        ws.focusOrder = 1_000_000 - index
        apply(status: row.status, unread: row.unread, to: &ws)
        return ws
    }

    /// The row the parts phase changes: an idle row on screen (no agent at work or asking, nothing unread, not pinned),
    /// else the first idle row of the Mac's order the list shows (not in a folded group), brought to the top of the
    /// clear part by `scroll` (false: the list has no such row). At n500 the top of the list is all Needs You and
    /// Pinned rows, so the phase found no row there and measured nothing (2977f00d, both lists).
    static func partsRow(onScreen: [Workspace], order: [Workspace], scroll: (String) -> Bool) -> String? {
        func idle(_ ws: Workspace) -> Bool { !ws.isWorking && !ws.needsAttention && !ws.hasUnread && !ws.isPinnedAnywhere }
        if let shown = onScreen.first(where: idle) { return shown.id }
        return order.first { idle($0) && $0.group?.isCollapsed != true && scroll($0.id) }?.id
    }

    /// The `index`th workspace the insert phase adds: a new loose row first in the Mac's order.
    static func added(_ index: Int, now: Date) -> Workspace {
        let id = "\(idPrefix)new\(index)"
        var ws = Workspace(id: id, macID: macID, title: "New workspace \(index + 1)", directory: "~/Development/cmux", branch: "main",
                           tabs: [WorkspaceTab(id: "\(id)-agent", kind: .agent, title: "main", harness: "codex")],
                           lastActivityAt: now, icon: "terminal")
        ws.activeTabID = "\(id)-agent"
        ws.sidebarIndex = -1 - index
        ws.focusOrder = 2_000_000 + index
        apply(status: index % 3 == 0 ? .working : .idle, unread: 0, to: &ws)
        return ws
    }

    static func apply(status: ListFixture.Status, unread: Int, to ws: inout Workspace) {
        let agent = ws.tabs.firstIndex { $0.kind == .agent }
        var tabs = ws.tabs
        if let agent {
            tabs[agent].agentStatus = status == .working ? .working : status == .needsYou ? .waiting : nil
            tabs[agent].waitingFor = status == .needsYou ? .permission : nil
        }
        // A row's tabs live in its payload box: set them only when they changed (a copy-on-write of the box).
        if tabs != ws.tabs { ws.tabs = tabs }
        ws.isWorking = status == .working
        ws.needsAttention = status == .needsYou
        ws.hasUnread = unread > 0 || status == .done || status == .failed || status == .needsYou
    }

    /// One change of `ListUpdateScript` applied to the row it names, as the Mac's next row publication carries it.
    static func apply(_ change: ListUpdateScript.Change, to ws: inout Workspace, now: Date) {
        switch change {
        case let .title(_, title):
            ws.title = title
        case let .detail(_, detail):
            ws.branch = detail
            if let agent = ws.tabs.firstIndex(where: { $0.kind == .agent }) {
                var tabs = ws.tabs
                tabs[agent].title = detail
                ws.tabs = tabs
            }
        case let .status(_, status):
            apply(status: status, unread: ws.hasUnread ? 1 : 0, to: &ws)
            if status == .idle { ws.hasUnread = false }
        case let .unread(_, count):
            ws.hasUnread = count > 0 || ws.needsAttention
        }
        ws.lastActivityAt = now
    }

    static func id(of change: ListUpdateScript.Change) -> String {
        switch change {
        case let .title(id, _), let .detail(id, _), let .status(id, _), let .unread(id, _): workspaceID(id)
        }
    }
}

/// A phase's frame numbers, as `ListBenchRecord` holds them.
struct ListBenchFrameStats: Equatable {
    var frames = 0
    var p50 = 0.0, p95 = 0.0, p99 = 0.0, max = 0.0
    var over8 = 0, over16 = 0
    var hitches = 0
    var hitchMsPerS = 0.0
    var cpuP50 = 0.0, cpuP95 = 0.0, cpuP99 = 0.0, cpuMax = 0.0
    var cpuOver8 = 0

    /// Nearest rank: the smallest value with at least `p` of the values at or under it.
    static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let rank = Int((p * Double(sorted.count)).rounded(.up))
        return sorted[Swift.min(sorted.count - 1, Swift.max(0, rank - 1))]
    }

    /// `intervals` and `cpu` in ms, one each a frame; `refresh` the display's frame, ms. A hitch is a frame
    /// presented later than 1.5 refreshes after the one before; its hitch time is what it took past one refresh.
    init(intervals: [Double], cpu: [Double], refresh: Double) {
        frames = intervals.count
        let sorted = intervals.sorted()
        p50 = Self.percentile(sorted, 0.5)
        p95 = Self.percentile(sorted, 0.95)
        p99 = Self.percentile(sorted, 0.99)
        max = sorted.last ?? 0
        over8 = intervals.filter { $0 > 8.83 }.count
        over16 = intervals.filter { $0 > 17.2 }.count
        var hitchMs = 0.0
        for interval in intervals where interval > refresh * 1.5 {
            hitches += 1
            hitchMs += interval - refresh
        }
        let seconds = intervals.reduce(0, +) / 1000
        hitchMsPerS = seconds > 0 ? hitchMs / seconds : 0
        let cpuSorted = cpu.sorted()
        cpuP50 = Self.percentile(cpuSorted, 0.5)
        cpuP95 = Self.percentile(cpuSorted, 0.95)
        cpuP99 = Self.percentile(cpuSorted, 0.99)
        cpuMax = cpuSorted.last ?? 0
        cpuOver8 = cpu.filter { $0 > 8.33 }.count
    }

    init() {}

    func fill(_ record: inout ListBenchRecord) {
        func r(_ value: Double) -> Double { (value * 100).rounded() / 100 }
        record.frames = frames
        (record.p50, record.p95, record.p99, record.max) = (r(p50), r(p95), r(p99), r(max))
        (record.over8ms, record.over16ms, record.hitches) = (over8, over16, hitches)
        record.hitchRatioMsPerS = r(hitchMsPerS)
        (record.mainCpuP50, record.mainCpuP95, record.mainCpuP99, record.mainCpuMax) = (r(cpuP50), r(cpuP95), r(cpuP99), r(cpuMax))
        record.counters["mainCpuOver8ms"] = Double(cpuOver8)
    }
}
#endif
