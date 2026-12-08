import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// A connection's first Workspaces list on a Mac that pages (`list-workspaces-page-v1`): the setup
/// asks for the first page, the rows are handed on in parts while the rest are read, and the whole
/// tree follows. Before, the setup asked for the whole tree as one reply (1.3 MB at 295
/// workspaces), so nothing drew until all of it had arrived, and the paging the list had was
/// never used for the list a person waits for.
@MainActor
@Suite(.serialized) struct WorkspaceFirstPagesTests {
    /// A fake Mac of 100 workspaces; `pageRows` 0 is one that does not page.
    private func daemon(pageRows: Int) -> LiveFloodDaemon {
        LiveFloodDaemon(load: .init(workspaces: 1, rows: 100, titleHz: 0, addEvery: 0, notifyEvery: 0, pageRows: pageRows))
    }

    private func bind(_ daemon: LiveFloodDaemon, macID: String) async -> (sync: WorkspaceSync, parts: [Int], whole: [Int]) {
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        var parts: [Int] = []
        var whole: [Int] = []
        sync.onFirstRows = { parts.append($0.workspaces.count) }
        sync.onTree = { whole.append($0.workspaces.count) }
        await sync.bind(daemon, macID: macID, owner: MockMacLink())
        return (sync, parts, whole)
    }

    /// Eight pages of 14: parts after pages 1, 2 and 4, never the last page, then the tree once.
    @Test func aMacKnownToPageShowsItsFirstListInParts() async {
        let macID = "first-pages-\(UUID().uuidString)"
        WorkspaceSync.notePages(true, macID: macID)
        defer { WorkspaceSync.forgetPages(macID: macID) }
        let bound = await bind(daemon(pageRows: 14), macID: macID)
        #expect(bound.parts == [14, 28, 56])
        #expect(bound.whole.first == 100)
        #expect(bound.sync.tree?.workspaces.count == 100)
        #expect(bound.sync.isBound)
        await bound.sync.unbind()
    }

    /// The first connection to a Mac asks for the first page too, never the whole tree as one reply
    /// (5.6 MB for 1,280 workspaces, which over cellular never came within the setup's bound): a Mac
    /// that pages shows its list in parts, as on a later connection, and is remembered as paging.
    @Test func aMacSeenForTheFirstTimeIsReadInPages() async {
        let macID = "first-pages-\(UUID().uuidString)"
        defer { WorkspaceSync.forgetPages(macID: macID) }
        #expect(WorkspaceSync.listsFirstPage(macID))
        let bound = await bind(daemon(pageRows: 14), macID: macID)
        #expect(bound.parts == [14, 28, 56])
        #expect(bound.whole.first == 100)
        #expect(WorkspaceSync.listsFirstPage(macID))
        await bound.sync.unbind()
    }

    /// A Mac seen for the first time that does not page is read whole, and the next setup with it
    /// asks for the whole tree.
    @Test func aMacSeenForTheFirstTimeThatDoesNotPageIsReadWholeAndRemembered() async {
        let macID = "first-pages-\(UUID().uuidString)"
        defer { WorkspaceSync.forgetPages(macID: macID) }
        let bound = await bind(daemon(pageRows: 0), macID: macID)
        #expect(bound.parts.isEmpty)
        #expect(bound.whole.first == 100)
        #expect(bound.sync.tree?.workspaces.count == 100)
        #expect(!WorkspaceSync.listsFirstPage(macID))
        await bound.sync.unbind()
    }

    /// A Mac that paged before and does not now (an older build runs there) is read whole again,
    /// never taken by the first page it may have answered, and is asked for the whole tree next time.
    @Test func aMacThatNoLongerPagesIsReadWhole() async {
        let macID = "first-pages-\(UUID().uuidString)"
        WorkspaceSync.notePages(true, macID: macID)
        defer { WorkspaceSync.forgetPages(macID: macID) }
        let bound = await bind(daemon(pageRows: 0), macID: macID)
        #expect(bound.parts.isEmpty)
        #expect(bound.whole.first == 100)
        #expect(bound.sync.tree?.workspaces.count == 100)
        #expect(!WorkspaceSync.listsFirstPage(macID))
        await bound.sync.unbind()
    }

    /// A tree that fits the first page comes whole in the setup, with nothing shown in parts.
    @Test func aShortListComesWholeInTheSetup() async {
        let macID = "first-pages-\(UUID().uuidString)"
        WorkspaceSync.notePages(true, macID: macID)
        defer { WorkspaceSync.forgetPages(macID: macID) }
        let bound = await bind(daemon(pageRows: 200), macID: macID)
        #expect(bound.parts.isEmpty)
        #expect(bound.whole.first == 100)
        await bound.sync.unbind()
    }
}
