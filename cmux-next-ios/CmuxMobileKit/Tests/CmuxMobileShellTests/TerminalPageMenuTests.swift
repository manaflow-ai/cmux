#if os(iOS)
import CmuxMobileModel
import CmuxMobileTerminal
import CmuxMobileWorkspaces
import SwiftUI
import Testing
@testable import CmuxMobileShell

/// The terminal page menu offers each action once (redundant-UI surfaces-04): Paste is the key
/// row's Paste key and the composer's + menu, Select All is in a selection's edit menu, and
/// Scroll to Bottom is the Jump to bottom pill, shown exactly when it applies.
@MainActor @Suite struct TerminalPageMenuTests {
    @Test func pageMenuHasNoRowTheDockOrEditMenuAlreadyOffers() throws {
        let source = GhosttyTerminalTabContent()
        source.frameStore = nil
        let store = AppStore.mock()
        let workspace = try #require(store.workspaces.first { $0.tabs.contains { $0.kind == .terminal } })
        let tab = try #require(workspace.tabs.first { $0.kind == .terminal })
        let titles = source.actions(for: tab, in: workspace).map(\.title)
        #expect(titles == ["Files and Links", "Find…", "Clear", "Select Text…", "Send Text…", "Scroll to Top"])
        #expect(!titles.contains("Paste"))
        #expect(!titles.contains("Select All"))
        #expect(!titles.contains("Scroll to Bottom"))
        source.reset()
    }
}
#endif
