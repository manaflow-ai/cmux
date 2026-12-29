import AppKit
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Verifies icon image reuse in ``WorkspaceHoverCardTimelineView`` and ``SidebarDoneFoldRowView``.
@MainActor @Suite struct SidebarIconReuseCacheTests {
    @Test func timelineViewCachesIconsPerKindAcrossReconfigures() throws {
        let view = WorkspaceHoverCardTimelineView()
        let now = Date()
        let first = [
            SidebarTimelineEntry(kind: .prompt, date: now.addingTimeInterval(-10), text: "Run tests"),
            SidebarTimelineEntry(kind: .finished, date: now.addingTimeInterval(-5), text: "Passed"),
        ]
        view.configure(first, width: 260, maxHeight: 200, textLines: 2, now: now)
        let promptIcon = try #require(view.cachedIcons[.prompt])
        let finishedIcon = try #require(view.cachedIcons[.finished])

        let second = [
            SidebarTimelineEntry(kind: .prompt, date: now.addingTimeInterval(-3), text: "Ship wave"),
            SidebarTimelineEntry(kind: .finished, date: now.addingTimeInterval(-1), text: "Merged"),
        ]
        view.configure(second, width: 260, maxHeight: 200, textLines: 2, now: now)
        #expect(view.cachedIcons[.prompt] === promptIcon)
        #expect(view.cachedIcons[.finished] === finishedIcon)
    }

    @Test func doneFoldRowReusesDisclosureChevronImagesAcrossToggles() throws {
        let row = SidebarDoneFoldRowView(key: .doneFold(SidebarDoneFoldID(section: .pinned, group: nil, kind: .done)))
        row.configure(SidebarRow(key: .doneFold(SidebarDoneFoldID(section: .pinned, group: nil, kind: .done)), y: 0, height: 28,
                                 section: .pinned, siblingIndex: 0, isLastInGroup: true, isCollapsed: true, childCount: 3))
        let collapsed = try #require(row.chevron.image)

        row.configure(SidebarRow(key: .doneFold(SidebarDoneFoldID(section: .pinned, group: nil, kind: .done)), y: 0, height: 28,
                                 section: .pinned, siblingIndex: 0, isLastInGroup: true, isCollapsed: false, childCount: 3))
        let expanded = try #require(row.chevron.image)
        #expect(expanded !== collapsed)

        row.configure(SidebarRow(key: .doneFold(SidebarDoneFoldID(section: .pinned, group: nil, kind: .done)), y: 0, height: 28,
                                 section: .pinned, siblingIndex: 0, isLastInGroup: true, isCollapsed: true, childCount: 4))
        #expect(row.chevron.image === collapsed)
    }
}
