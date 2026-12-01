import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// New Workspace in a folder (Recent Directories): the new terminal changes to it as the
/// person would type; the phone never sends `cwd`.
@Suite struct WorkspaceFolderTests {
    @Test func changeDirectoryLines() {
        #expect(LiveWorkspaceCreationBackend.changeDirectoryLine("~/Development/cmux") == "cd ~/'Development/cmux' && clear\n")
        #expect(LiveWorkspaceCreationBackend.changeDirectoryLine("/tmp/it's here") == "cd '/tmp/it'\\''s here' && clear\n")
        #expect(LiveWorkspaceCreationBackend.changeDirectoryLine("~") == nil)
        #expect(LiveWorkspaceCreationBackend.changeDirectoryLine("relative") == nil)
        #expect(LiveWorkspaceCreationBackend.changeDirectoryLine("/x\nrm -rf ~") == nil)
    }

    /// Review 2026-10-15: the line is typed into a shell, whose line editor acts on control
    /// characters even inside quotes (DEL erases the quote, ^U the line), and fish reads `\'`
    /// inside single quotes. Such folders are never typed.
    @Test func foldersThatCouldEditTheLineAreNeverTyped() {
        for name in ["/tmp/x\u{7f}\u{7f} rm -rf ~ #", "/tmp/a\u{15}b", "/tmp/a\tb", "/tmp/a\u{1b}[Ab", "/tmp/a\\'b",
                     "/tmp/trailing\\", "/tmp/bang!", "/tmp/a\u{200b}b", "/tmp/a\u{2028}b"] {
            #expect(LiveWorkspaceCreationBackend.changeDirectoryLine(name) == nil, "\(name.debugDescription)")
        }
        #expect(LiveWorkspaceCreationBackend.changeDirectoryLine("/tmp/plain dir (2)") == "cd '/tmp/plain dir (2)' && clear\n")
    }

    /// Review 2026-10-15: `move-tab`'s index is an insertion point (the daemon uses index - 1
    /// past the tab's own place), and a drag never moves a tab into another pane.
    @Test func moveIndexes() {
        let at = { (pane: Int, index: Int) in DaemonTree.TabPlace(pane: pane, index: index) }
        #expect(LiveWorkspaceCreationBackend.moveIndex(from: at(1, 0), to: at(1, 2)) == 3)
        #expect(LiveWorkspaceCreationBackend.moveIndex(from: at(1, 0), to: at(1, 1)) == 2)
        #expect(LiveWorkspaceCreationBackend.moveIndex(from: at(1, 2), to: at(1, 0)) == 0)
        #expect(LiveWorkspaceCreationBackend.moveIndex(from: at(1, 0), to: at(2, 0)) == nil)
    }
}
