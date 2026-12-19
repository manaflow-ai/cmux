import CmuxNextDesign
import Foundation

extension SidebarModel {
    /// Applies the model's row-presentation options (everything `SidebarLayoutOptions.rowContent`,
    /// `SidebarLayout.machineLabel` and `SidebarLayoutMetrics.resolved` read) onto `o`.
    func applyRowPresentationOptions(to o: inout SidebarLayoutOptions) {
        o.workspaceRow = workspaceRow
        o.expanded = expanded
        o.detailedStatus = detailedStatus
        o.showsTimestamps = showsTimestamps
        (o.showsColors, o.colorIndicator) = (showsColors, colorIndicator)
        o.flattensMachines = !groupsByComputer
        let listed = sections.compactMap(\.machine)
        if let machines = RustSidebarModel.listMachines(listed, cache: machineMarks, attention: { Strings.attentionStatus($0) != nil },
                                                        groupsByComputer: groupsByComputer, showsLocalMachine: showsLocalMachine) {
            for at in machines.statusLabelsAt where listed.indices.contains(at) {
                o.machineStatusLabels[listed[at].id] = Strings.attentionStatus(listed[at].status)
            }
            o.cloudMachines = Set(machines.cloud.map { MachineID($0) })
            for at in machines.markedAt where listed.indices.contains(at) { o.machines[listed[at].id] = listed[at] }
        }
        // Relative times (`2h`) count from this minute; otherwise the start of today, so options stay equal all day.
        o.relativeTimes = showsTimestamps && relativeTimestamps
        o.now = o.relativeTimes ? Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.down) * 60)
            : startOfToday()
    }

    /// Lightweight options for in-place workspace row patches (`SidebarListView.patchRowsNow`): skips structural-only
    /// inputs (`rowOptions`, `settledChats`, `filterMatches`, `openDoneFolds`, `openShowMore`) that row content never reads.
    func rowPatchOptions() -> SidebarLayoutOptions {
        var o = SidebarLayoutOptions()
        o.rowContents = rowContents
        o.workspacesAsTabs = SidebarTunables.workspacesAsTabsOn
        applyRowPresentationOptions(to: &o)
        return o
    }

    /// Start of today in the current calendar and timezone, cached until midnight or a calendar/timezone change so
    /// high-frequency row patches do not bridge into `Calendar.current.startOfDay` on every tick.
    func startOfToday(now: Date = Date()) -> Date {
        let tz = TimeZone.current
        let calID = Calendar.current.identifier
        if let cached = dayBoundsCache, cached.timeZone == tz, cached.calendar == calID, now >= cached.start, now < cached.end {
            return cached.start
        }
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: now)
        if let end = calendar.date(byAdding: .day, value: 1, to: start) {
            dayBoundsCache = (start, end, tz, calID)
        }
        return start
    }
}
