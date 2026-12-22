import CmuxNextDesign
import Foundation

/// Compact revision counters and caches held on `SidebarModel` so `@ObservationIgnored` applies to one stored property
/// and high-frequency workspace switches / row patches avoid deep comparisons and repeated `Calendar` bridges.
@MainActor
struct SidebarModelCaches {
    var profilesRevision: UInt64 = 0
    var layoutRevision: UInt64 = 0
    var itemInfoRevision: UInt64 = 0
    var transientTopItemsRevision: UInt64 = 0
    var dayBounds: (start: Date, end: Date, timeZone: TimeZone, calendar: Calendar.Identifier)?
    var resolvedItemInfo: (revision: UInt64, infos: [LayoutItemID: SidebarItemInfo])?

    /// Start of today in the current calendar and timezone, cached until midnight or a calendar/timezone change.
    mutating func startOfToday(now: Date = Date()) -> Date {
        let tz = TimeZone.current
        let calID = Calendar.current.identifier
        if let cached = dayBounds, cached.timeZone == tz, cached.calendar == calID, now >= cached.start, now < cached.end {
            return cached.start
        }
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: now)
        if let end = calendar.date(byAdding: .day, value: 1, to: start) {
            dayBounds = (start, end, tz, calID)
        }
        return start
    }
}

/// Builds lightweight `SidebarLayoutOptions` for in-place workspace row patches (`SidebarListView.patchRowsNow`),
/// skipping structural-only inputs (`rowOptions`, `settledChats`, `filterMatches`, `openDoneFolds`, `openShowMore`)
/// that row content never reads.
@MainActor
enum SidebarRowPatchOptions {
    static func applyPresentation(from model: SidebarModel, to o: inout SidebarLayoutOptions) {
        o.workspaceRow = model.workspaceRow
        o.expanded = model.expanded
        o.detailedStatus = model.detailedStatus
        o.showsTimestamps = model.showsTimestamps
        (o.showsColors, o.colorIndicator) = (model.showsColors, model.colorIndicator)
        let listed = model.sections.compactMap(\.machine)
        // A workspace provider needs its creation header before it has any rows.
        // Keep saved grouping preferences intact when that device leaves the list.
        let offersWorkspaces = listed.contains(where: \.showsWorkspaceShortcuts)
        o.flattensMachines = !(offersWorkspaces || model.groupsByComputer)
        if offersWorkspaces { o.showsSoleMachineHeader = true }
        if let machines = RustSidebarModel.listMachines(listed, cache: model.machineMarks, attention: { Strings.attentionStatus($0) != nil },
                                                        groupsByComputer: !o.flattensMachines, showsLocalMachine: offersWorkspaces || model.showsLocalMachine) {
            for at in machines.statusLabelsAt where listed.indices.contains(at) {
                o.machineStatusLabels[listed[at].id] = Strings.attentionStatus(listed[at].status)
            }
            o.cloudMachines = Set(machines.cloud.map { MachineID($0) })
            for at in machines.markedAt where listed.indices.contains(at) { o.machines[listed[at].id] = listed[at] }
        }
        o.relativeTimes = model.showsTimestamps && model.relativeTimestamps
        o.now = o.relativeTimes ? Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.down) * 60)
            : model.modelCaches.startOfToday()
    }

    static func make(from model: SidebarModel) -> SidebarLayoutOptions {
        var o = SidebarLayoutOptions()
        o.rowContents = model.rowContents
        o.workspacesAsTabs = SidebarTunables.workspacesAsTabsOn
        applyPresentation(from: model, to: &o)
        return o
    }
}
