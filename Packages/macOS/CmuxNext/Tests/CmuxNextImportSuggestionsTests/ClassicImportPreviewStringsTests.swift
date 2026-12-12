@testable import CmuxNextImportSuggestions
import Foundation
import Testing

/// The classic import prompt lists what comes over, one row a kind with its symbol, never a zero count (Leo 2026-11-15,
/// on a label-and-number list: "this is kinda strange. what happened here?"; 2026-12-11, on three loose sentences: a
/// wall of text), then only the cautions that apply, that classic stays as it is, and at launch where the import waits.
struct ClassicImportPreviewStringsTests {
    typealias Strings = ClassicImportPreviewStrings

    @Test func leosSaveListsOnlyWhatComesOver() {
        let counts = Strings(workspaces: 8, browserTabs: 2, agentChats: 1)
        #expect(counts.rows.map(\.title) == [Strings.workspaces(8), Strings.agentSessions(1), Strings.browserTabs(2)])
        #expect(Set(counts.rows.map(\.symbol)).count == counts.rows.count, "each row has its own symbol")
        #expect(!counts.rows.contains { $0.title == Strings.sshWorkspaces(0) })
        #expect(counts.notes(app: "cmux", classicRunning: false, atLaunch: true) == [Strings.reassurance(atLaunch: true)])
    }

    /// Agents resume in their own terminals now, so no row calls them chats.
    @Test func agentsResumeInTheirTerminals() {
        let row = Strings(workspaces: 1, agentChats: 3).rows[1]
        #expect(row.title == Strings.agentSessions(3) && row.title.contains("terminal") && !row.title.lowercased().contains("chat"))
        #expect(Strings.consentRows.contains { $0.title == Strings.rowAgents })
        #expect(!Strings.consentRows.contains { $0.title.lowercased().contains("chat") })
    }

    @Test func onlyTheLaunchSaysWhereTheImportWaits() {
        let counts = Strings(workspaces: 3)
        #expect(counts.notes(app: "cmux", classicRunning: false, atLaunch: false) == [Strings.untouched])
        #expect(Strings.reassurance(atLaunch: true).hasSuffix(Strings.later))
    }

    @Test func cautionsShowOnlyWhenTheyApply() {
        let counts = Strings(workspaces: 12, sshWorkspaces: 2, skippedCloudVMs: 2, cleanup: 3)
        let notes = counts.notes(app: "cmux NIGHTLY", classicRunning: true, atLaunch: false)
        #expect(notes == [String(format: Strings.stillOpen, "cmux NIGHTLY"), Strings.cloudVMsSkipped(2), Strings.interruptedClose(3),
                          Strings.untouched], "\(notes)")
        #expect(counts.rows.map(\.title) == [Strings.workspaces(12), Strings.sshWorkspaces(2)])
        #expect(counts.saved(app: "cmux NIGHTLY", savedAt: Date(), classicRunning: true).contains("cmux NIGHTLY"))
    }

    @Test func appNameFollowsTheClassicChannel() {
        #expect(Strings.appName("com.cmuxterm.app") == "cmux")
        #expect(Strings.appName("com.cmuxterm.app.nightly") == "cmux NIGHTLY")
        #expect(Strings.appName("com.cmuxterm.app.debug.foo") == "cmux DEV")
    }
}
