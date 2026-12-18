#if os(iOS)
import CmuxMobileModel
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

@MainActor
@Suite struct WorkspaceHostBarTests {
    @Test func onlyPhoneSplitDetailsNeedTheCustomBarBeforeIOS27() {
        #expect(WorkspaceScreen.usesHostBar(splitDetail: false, idiom: .phone))
        #expect(WorkspaceScreen.usesHostBar(splitDetail: false, idiom: .pad))
        #expect(WorkspaceScreen.usesHostBar(splitDetail: true, idiom: .pad))
        if #available(iOS 27.0, *) {
            #expect(WorkspaceScreen.usesHostBar(splitDetail: true, idiom: .phone))
        } else {
            #expect(!WorkspaceScreen.usesHostBar(splitDetail: true, idiom: .phone))
        }
    }

    /// Select Tabs draws the whole row (its controls and the count), so the bar shows no title of
    /// its own then, on iPhone as on iPad: left in on iPhone, the workspace's Mac line ran under
    /// the mode's Close and More.
    @Test func selectingTabsReplacesTheGridTitleUntilDone() throws {
        let store = AppStore.mock()
        let workspace = try #require(store.workspaces.first)
        let source = WorkspaceTabsSource(store: store, workspaceID: workspace.id)
        let grid = WorkspaceHostBar(source: source, shown: true, showsGrid: .constant(true), requestsCloseAll: .constant(false))
        let page = WorkspaceHostBar(source: source, shown: true, showsGrid: .constant(false), requestsCloseAll: .constant(false))
        #expect(!page.showsGridTitle)
        #expect(grid.showsGridTitle)
        source.overviewSelectingChanged(true)
        #expect(!grid.showsGridTitle)
        #expect(!page.showsGridTitle)
        source.overviewSelectingChanged(false)
        #expect(grid.showsGridTitle)
    }
}
#endif
