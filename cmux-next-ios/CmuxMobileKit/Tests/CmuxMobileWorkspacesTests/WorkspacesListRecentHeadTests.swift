import SwiftUI
import Testing
@testable import CmuxMobileWorkspaces

#if os(iOS)
/// The head of the Workspaces list's run under Needs You and Pinned (redundant-UI audit
/// workspaces-05, I49): over the Mac's own order it is a blank break, never a "Workspaces" title
/// under the page's "Workspaces" title (the Mac's one list has no heading); over the phone's newest
/// first order it is "Recent".
@MainActor @Suite struct WorkspacesListRecentHeadTests {
    @Test func theMacsOrderHasNoTitle() {
        #expect(WorkspacesList.recentHead(isMacOrder: true) == .gap)
        if case let .title(title) = WorkspacesList.recentHead(isMacOrder: true) {
            Issue.record("the Mac's order is titled \(title)")
        }
    }

    @Test func newestFirstIsRecent() {
        #expect(WorkspacesList.recentHead(isMacOrder: false) == .title("Recent"))
    }

    /// The break is not a row and draws no margin of its own.
    @Test func theBreakIsNotARow() {
        #expect(!WorkspacesListItem.gap.isRow)
        #expect(WorkspacesListController.margins(.gap) == .init())
    }
}
#endif
