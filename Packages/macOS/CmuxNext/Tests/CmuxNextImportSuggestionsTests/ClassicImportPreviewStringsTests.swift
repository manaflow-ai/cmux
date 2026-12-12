@testable import CmuxNextImportSuggestions
import Foundation
import Testing

/// The classic import prompt reads as sentences (Leo 2026-11-15, on the label-and-number list it replaced: "this is
/// kinda strange. what happened here?"): what comes over with no zero counts, what opening it does, no caution that
/// does not apply. The launch and Settings › Import show the same lines.
struct ClassicImportPreviewStringsTests {
    typealias Strings = ClassicImportPreviewStrings

    @Test func leosSaveReadsAsThreeSentencesWithoutZeroCounts() {
        let lines = Strings(workspaces: 8, browserTabs: 2, agentChats: 1).lines(app: "cmux", savedAt: Date(),
                                  classicRunning: false)
        #expect(lines.count == 2, "\(lines)")
        #expect(lines[0].hasPrefix(Strings.workspaces(8)), "\(lines)")
        #expect(lines[0].contains(Strings.browserTabs(2)) && lines[0].contains(Strings.agentChats(1)), "\(lines)")
        #expect(!lines[0].contains(Strings.sshWorkspaces(0)) && !lines[0].contains(Strings.filePages(0)), "\(lines)")
        #expect(lines[1].contains(Strings.pagesLoad) && lines[1].contains(Strings.chatsResume) && !lines[1].contains(Strings.hostsConnect),
                "\(lines)")
    }

    @Test func noCountsReadsAsSummaryAndHowItOpens() {
        let counts = Strings(workspaces: 3)
        let lines = counts.lines(app: "cmux", savedAt: Date(), classicRunning: false)
        #expect(lines == [counts.summary(app: "cmux", savedAt: Date(), classicRunning: false), Strings.opensAsSaved])
    }

    @Test func cautionsShowOnlyWhenTheyApply() {
        let counts = Strings(workspaces: 12, sshWorkspaces: 2, skippedCloudVMs: 2, cleanup: 3)
        let lines = counts.lines(app: "cmux NIGHTLY", savedAt: Date(), classicRunning: true)
        #expect(lines.contains(String(format: Strings.stillOpen, "cmux NIGHTLY")), "\(lines)")
        #expect(lines.contains(Strings.cloudVMsSkipped(2)) && lines.last == Strings.interruptedClose(3), "\(lines)")
        #expect(lines[1].contains(Strings.hostsConnect) && !lines[1].contains(Strings.pagesLoad), "\(lines)")
    }

    @Test func appNameFollowsTheClassicChannel() {
        #expect(Strings.appName("com.cmuxterm.app") == "cmux")
        #expect(Strings.appName("com.cmuxterm.app.nightly") == "cmux NIGHTLY")
        #expect(Strings.appName("com.cmuxterm.app.debug.foo") == "cmux DEV")
    }
}
