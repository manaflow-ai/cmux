import CmuxNextAgentPane
import Foundation
import Testing

/// A restored blank chat with a draft is no New Tab page, so a sidebar row reads whether its tab has a draft: a tab
/// that gets or loses one is named, and a write that changes neither (another text, the same text) names nothing.
@MainActor @Suite struct AgentUnsentDraftsRowChangesTests {
    static func drafts(_ probe: RowChangesProbe, file: URL? = nil, files: AgentPaneStateFiles = AgentPaneStateFiles()) -> AgentUnsentDrafts {
        AgentUnsentDrafts(file: file, files: files, localMachine: { "this-mac" }, rows: probe.rows)
    }

    @Test func aTabThatGetsOrLosesItsDraftIsNamed() {
        let probe = RowChangesProbe(), drafts = Self.drafts(probe)
        #expect(probe.took { drafts.set("hello", for: "tab-1") } == ["tab:tab-1"])
        #expect(probe.took { drafts.set("hello", for: "tab-1") }.isEmpty)
        // Another text: the tab had a draft and has one.
        #expect(probe.took { drafts.set("hello there", for: "tab-1") }.isEmpty)
        #expect(probe.took { drafts.typed("hello there, again", for: "tab-1") }.isEmpty)
        #expect(probe.took { drafts.set("  ", for: "tab-1") } == ["tab:tab-1"])
        #expect(probe.took { drafts.set("", for: "tab-1") }.isEmpty)
        #expect(!drafts.hasDraft("tab-1"))
    }

    /// Another machine's tab is named by its own id (its machine is in the slot, not in the name), and this Mac's
    /// tab of the same id is not touched.
    @Test func aRemoteTabsDraftNamesThatTab() {
        let probe = RowChangesProbe(), drafts = Self.drafts(probe)
        #expect(probe.took { drafts.set("remote", for: "tab-1", machine: "cloud-1") } == ["tab:tab-1"])
        #expect(drafts.hasDraft("tab-1", machine: "cloud-1") && !drafts.hasDraft("tab-1"))
        #expect(probe.took { drafts.set("", for: "tab-1", machine: "cloud-1") } == ["tab:tab-1"])
    }

    @Test func aMovedDraftNamesBothIdsAndAMoveOfNoDraftNothing() {
        let probe = RowChangesProbe(), drafts = Self.drafts(probe)
        drafts.set("hello", for: "provisional")
        #expect(probe.took { drafts.move("provisional", to: "tab-9") } == ["tab:provisional", "tab:tab-9"])
        #expect(probe.reports.count == 1)
        #expect(drafts.hasDraft("tab-9") && !drafts.hasDraft("provisional"))
        #expect(probe.took { drafts.move("provisional", to: "tab-9") }.isEmpty)
        #expect(probe.took { drafts.move("tab-9", to: "tab-9") }.isEmpty)
    }

    /// A window's leftover slot is kept with the drafts and is no tab's.
    @Test func aWindowsLeftoverNamesNoTab() {
        let probe = RowChangesProbe(), drafts = Self.drafts(probe)
        let named = probe.took {
            drafts.leave("left behind", inWindow: "window-1")
            drafts.tookLeftover("left behind", inWindow: "window-1")
        }
        #expect(named.isEmpty && probe.alls.isEmpty)
    }

    /// The drafts a file held are named as they load: those tabs have a draft from then on, and no other row is told.
    @Test func aLoadNamesTheTabsTheFileHeld() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "unsent-draft-rows-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: AgentUnsentDrafts.fileName)
        let saved = ["tab-1": "one", "cloud-1\u{0}tab-2": "two", "left-in-new-chat:window-1": "left"]
        try JSONEncoder().encode(saved).write(to: file)
        let probe = RowChangesProbe()
        var loaded: AgentUnsentDrafts?
        #expect(probe.took { loaded = Self.drafts(probe, file: file) } == ["tab:tab-1", "tab:tab-2"])
        #expect(probe.reports.count == 1 && probe.alls.isEmpty)
        #expect(loaded?.hasDraft("tab-1") == true && loaded?.hasDraft("tab-2", machine: "cloud-1") == true)
        #expect(loaded?.leftover(inWindow: "window-1") == "left")
        // No file: nothing loads, nothing is named.
        #expect(probe.took { _ = Self.drafts(probe, file: directory.appending(path: "none.json")) }.isEmpty)
    }
}
