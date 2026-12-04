import CmuxNextWakeups
import Foundation

// `sidebar.relativeTimestamps` (off by default): rows read `5m`, `2h`, so their labels age while nothing else
// changes. One deadline per list, armed only while relative times show (`SidebarRelativeTimesTick`): a quiet
// list updates realized visible rows' timestamp labels in place as a label turns (never rebuilding full row
// caches or layout), and offscreen rows refresh lazily when scrolled into view (`WorkspaceRowView.syncStaleRelativeTime`).
// With the setting off nothing is scheduled.
extension SidebarListView {
    /// Arms (or drops) the next relative-time refresh after a reload or tick.
    func scheduleRelativeTimesTick(now: Date = Date()) {
        guard model.showsTimestamps, model.relativeTimestamps,
              let delay = SidebarRelativeTimesTick.delay(workspaces.values.lazy.compactMap(\.rowAge), now: now)
        else {
            relativeTimesTick.cancel()
            return
        }
        relativeTimesTick.schedule(after: delay) { @MainActor [weak self] in
            self?.refreshVisibleRelativeTimes()
        }
    }

    /// Updates relative timestamp labels in place on currently mounted workspace row views, avoiding a full
    /// O(N) reload, then re-arms the next tick.
    func refreshVisibleRelativeTimes(now: Date = Date()) {
        guard model.showsTimestamps, model.relativeTimestamps else {
            relativeTimesTick.cancel()
            return
        }
        let minute = Self.relativeTimeMinute(for: now)
        let ages = spliceBase?.options.ages ?? AgeTextCache()
        for (key, view) in rowViews {
            guard case let .workspace(id) = key,
                  let rowView = view as? WorkspaceRowView,
                  let ws = workspaces[id],
                  let rowAge = ws.rowAge,
                  var row = displayed.row(for: key),
                  let content = row.content,
                  let updated = Self.updatedRelativeTime(content, rowAge: rowAge, minute: minute, ages: ages) else { continue }
            displayed.setContent(updated, for: key)
            row.content = updated
            rowView.applyRelativeTime(content: updated, row: row)
        }
        scheduleRelativeTimesTick(now: now)
    }

    /// Floors `now` to the current whole minute, matching `SidebarModel.listOptions()`.
    nonisolated static func relativeTimeMinute(for now: Date) -> Date {
        Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 60).rounded(.down) * 60)
    }

    /// Returns `content` with relative timestamp fields refreshed for `minute`, or `nil` when unchanged.
    nonisolated static func updatedRelativeTime(_ content: WorkspaceRowContent, rowAge: Date, minute: Date,
                                                ages: AgeTextCache) -> WorkspaceRowContent? {
        guard content.time != nil || content.badgeTime != nil else { return nil }
        let label = WorkspaceRowContent.ageText(rowAge, now: minute, ages: ages, relative: true)
        var updated = content
        var changed = false
        if updated.time != nil, updated.time != label {
            updated.time = label
            changed = true
        }
        if updated.badgeTime != nil, updated.badgeTime != label {
            updated.badgeTime = label
            changed = true
        }
        return changed ? updated : nil
    }
}
