#if os(iOS)
@testable import CmuxMobileModel
import Testing
@testable import CmuxMobileWorkspaces

/// Browse Folders…'s first-use note is worded only while it is asked. Its modifier's body runs
/// each time the Workspaces page's does, and it worded the title for a Mac with no name on every
/// pass: 17 of the 21.5 ms one pass took inside a frame of a Chief conversation (2026-12-12).
/// On the main actor: the modifier is a SwiftUI one, and its wording runs there (off it, the
/// test process stopped on the actor check).
@MainActor
@Suite struct MacFolderPromptsTests {
    @Test func nothingIsWordedWhileNothingIsAsked() {
        #expect(MacFolderPrompts.title(asking: nil) == "")
    }

    @Test func theNoteNamesTheMacItIsAskedFor() {
        let title = MacFolderPrompts.title(asking: MacFolderBrowsing.Ask(macID: "m1", macName: "Studio"))
        #expect(title == MacFolderPrompts.title("Studio"))
        #expect(title.contains("Studio"))
    }
}
#endif
