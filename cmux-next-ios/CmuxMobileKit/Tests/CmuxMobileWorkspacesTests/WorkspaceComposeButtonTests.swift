#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// Aziz, 2026-12-07: the task composer and the top-right New Workspace button are gone; the + at the
/// bottom right is the workspace compose button, which morphs into a panel of the ways to start, as
/// Slack's does. These fail if either old entry point comes back or the button leaves the list.
@Suite struct WorkspaceComposeButtonTests {
    static var sources: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
    }

    static func source(_ path: String) throws -> String {
        try String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8)
    }

    @Test func theTaskComposerAndItsButtonAreGone() {
        for retired in ["CmuxMobileWorkspaces/TaskComposerScreen.swift", "CmuxMobileWorkspaces/TaskComposerSheets.swift",
                        "CmuxMobileWorkspaces/NewTaskFloatingButton.swift"] {
            #expect(!FileManager.default.fileExists(atPath: Self.sources.appendingPathComponent(retired).path), "\(retired)")
        }
    }

    @Test func noScreenPlacesTheNewTaskButton() throws {
        for file in ["CmuxMobileShell/Screens.swift", "CmuxMobileShell/ShellTabs.swift"] {
            #expect(!(try Self.source(file)).contains("newTaskButton("), "\(file)")
        }
    }

    /// The top bar keeps only the filter and view options; New Workspace is the compose button over
    /// the list, which leaves its room under the last row.
    @Test func newWorkspaceIsTheComposeButtonNotAToolbarItem() throws {
        let list = try Self.source("CmuxMobileWorkspaces/WorkspacesList.swift")
        #expect(!list.contains("NewWorkspaceButton("))
        #expect(!list.contains("Label(\"New Workspace\", systemImage: \"square.and.pencil\")"))
        #expect(list.contains(".overlay { WorkspaceComposeHost(host: self) }"))
        #expect(list.contains(".environment(\\.cmuxMobileFloatingBottomRoom, WorkspaceComposeButton.room)"))
    }

    /// With no Mac to create on it shows dimmed and does nothing, and an open panel closes.
    @Test func withNoTargetMacItIsDisabled() throws {
        let button = try Self.source("CmuxMobileWorkspaces/WorkspaceComposeButton.swift")
        #expect(button.contains(".disabled(target == nil)"))
        #expect(button.contains(".onChange(of: target == nil) { _, gone in if gone { setOpen(false) } }"))
    }

    /// Slack's geometry: a 56 pt circle 12 pt above the tab bar; the open panel's corners are
    /// concentric with its primary pill's.
    @Test func geometryMatchesSlacks() {
        #expect(WorkspaceComposeButton.size == 56)
        #expect(WorkspaceComposeButton.room == WorkspaceComposeButton.size + WorkspaceComposeButton.gap)
        #expect(WorkspaceComposeButton.panelRadius == WorkspaceComposeButton.pillHeight / 2 + WorkspaceComposeButton.pillInset)
        #expect(WorkspaceComposeButton.size >= 44)
        #expect(WorkspaceComposeButton.pillHeight >= 44)
    }

    @Test func namesFoldersAndAgentsAsTheMenuDid() {
        #expect(WorkspaceComposeButton.folderName("~") == "Home")
        #expect(WorkspaceComposeButton.folderName("/Users/a/code/cmux") == "cmux")
        #expect(WorkspaceComposeButton.agentName("claude") == "Claude")
        #expect(WorkspaceComposeButton.agentName("gemini") == "Gemini")
    }
}
#endif
