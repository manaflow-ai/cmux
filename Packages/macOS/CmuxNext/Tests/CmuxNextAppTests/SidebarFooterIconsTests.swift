import AppKit
@testable import CmuxNextSidebar
import Testing

/// The t3-code look's foot row (`sidebar.footerIcons`) and project badges (`sidebar.folderHeader.badge`).
@MainActor struct SidebarFooterIconsTests {
    @Test func offOrWithNoRoomDrawsNoneAndLeavesSearchsEnd() {
        let icons = SidebarFooterIcons()
        #expect(icons.place(shown: false, start: 0, end: 200, midY: 10, side: 20, scale: 2) == 200)
        #expect(icons.buttons.allSatisfy { $0.isHidden })
        // Three 20 pt buttons need about 64 pt: a 40 pt gap shows none, never a partial row.
        #expect(icons.place(shown: true, start: 160, end: 200, midY: 10, side: 20, scale: 2) == 200)
        #expect(icons.buttons.allSatisfy { $0.isHidden })
    }

    @Test func onTheyLineUpBeforeSearchInActionOrder() {
        let icons = SidebarFooterIcons()
        let minX = icons.place(shown: true, start: 0, end: 200, midY: 10, side: 20, scale: 2)
        #expect(minX < 200)
        let frames = icons.buttons.map(\.frame)
        #expect(icons.buttons.allSatisfy { !$0.isHidden })
        #expect(zip(frames, frames.dropFirst()).allSatisfy { $0.maxX <= $1.minX })
        #expect((frames.last?.maxX ?? 0) < 200)
        #expect(SidebarFooterIcons.actions == ["openSettings", "openDiffViewer", "chief.openUsage"])
    }

    @Test func aFolderBadgeReadsItsProjectsInitials() {
        #expect(FolderHeaderRowView.initials("~/Projects/acme-web") == "AW")
        #expect(FolderHeaderRowView.initials("~/Projects/orders") == "OR")
        #expect(FolderHeaderRowView.initials("/src/my_app.v2") == "MA")
    }
}
