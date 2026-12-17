#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// The Workspaces list's subtitle, section titles and agent lines come from the Workspaces catalog
/// (before: literals, English beside a translated title and tab bar).
@Suite struct WorkspacesListTextTests {
    @Test func subtitleCounts() {
        #expect(ListText.needYou(1) == "1 needs you")
        #expect(ListText.needYou(3) == "3 need you")
        #expect(ListText.macsOnline(1, of: 2) == "1 of 2 Macs online")
        #expect(ListText.offlineLastKnown == "Offline · last known")
        #expect(ListText.refreshFailedLastKnown == "Couldn't refresh · last known")
    }

    @Test func sectionsAndRowLines() {
        #expect(ListText.needsYouTitle == "Needs You")
        #expect(ListText.pinnedTitle == "Pinned")
        #expect(ListText.recentTitle == "Recent")
        #expect(ListText.needsYou == "Needs you")
        #expect(ListText.working == "Working")
        #expect(ListText.agentWorking("Codex") == "Codex is working")
        #expect(ListText.creating == "Creating")
    }

    /// A row's VoiceOver words "pinned" and "offline" were literals: a German phone read
    /// "cmux, pinned, …" and "…, offline, …" in English inside an otherwise German label.
    @Test func spokenPinnedAndOfflineComeFromTheCatalog() throws {
        let german = Locale(identifier: "de")
        #expect(PlainCopy.text("mobile.workspaces.spoken.pinned", "pinned", german) == "angeheftet")
        #expect(PlainCopy.text("mobile.workspaces.offline", "offline", german) == "offline")
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("../Sources/CmuxMobileWorkspaces/WorkspacesList.swift").standardizedFileURL, encoding: .utf8)
        #expect(!source.contains("parts.append(\"pinned\")"))
        #expect(!source.contains("return [\"offline\""))
    }
}
#endif
