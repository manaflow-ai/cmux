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

    @Test func selectingTabsReplacesTheIPadGridTitleUntilDone() throws {
        let store = AppStore.mock()
        let workspace = try #require(store.workspaces.first)
        let source = WorkspaceTabsSource(store: store, workspaceID: workspace.id)
        let grid = WorkspaceHostBar(source: source, shown: true, showsGrid: .constant(true), requestsCloseAll: .constant(false))
        let page = WorkspaceHostBar(source: source, shown: true, showsGrid: .constant(false), requestsCloseAll: .constant(false))
        #expect(!page.showsGridTitle(idiom: .pad))
        #expect(grid.showsGridTitle(idiom: .pad))
        source.overviewSelectingChanged(true)
        #expect(!grid.showsGridTitle(idiom: .pad))
        #expect(grid.showsGridTitle(idiom: .phone))
        source.overviewSelectingChanged(false)
        #expect(grid.showsGridTitle(idiom: .pad))
    }
}
#endif
