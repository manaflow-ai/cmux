#if os(iOS)
import Testing
@testable import CmuxMobileWorkspaces

/// "Updating…" over a part of a list shows at once; over a whole list refreshed under the person it
/// waits the quiet bound (the rig on bfdc3688: 10 s of a partial list with nothing said).
@MainActor
@Suite struct WorkspacesPartialUpdatingTests {
    @Test func aPartShowsUpdatingAtOnceAndAWholeListWaitsTheBound() {
        #expect(WorkspacesList.showsUpdating(gateShown: false, updatesOverRows: true, partial: true))
        #expect(!WorkspacesList.showsUpdating(gateShown: false, updatesOverRows: true, partial: false))
        #expect(WorkspacesList.showsUpdating(gateShown: true, updatesOverRows: true, partial: false))
        // The page's own load or failure says it (no rows to update over): no toast, part or not.
        #expect(!WorkspacesList.showsUpdating(gateShown: false, updatesOverRows: false, partial: true))
    }

    /// Stale rows read again (a resume over last-known rows) say it at once too, as a part does;
    /// only a whole live list waits the bound. No read, nothing to say.
    @Test func staleRowsReadAgainSayUpdatingAtOnce() {
        #expect(WorkspacesList.saysAtOnce(partial: false, reading: true, live: false))
        #expect(WorkspacesList.saysAtOnce(partial: true, reading: true, live: true))
        #expect(!WorkspacesList.saysAtOnce(partial: false, reading: true, live: true))
        #expect(!WorkspacesList.saysAtOnce(partial: true, reading: false, live: false))
    }
}
#endif
