import CmuxNextDaemonService
import Foundation
import Testing

/// A Close Tab press aimed at what the press before it emptied closes nothing and says so (`PaneCloseAim`).
/// The emptied pane can be its workspace's last: then a workspace closed and the window shows another one,
/// with panes that all stand. The notice is one sentence for both closes, so it may not say that a pane
/// closed, nor send the next press to "this pane".
@Suite struct CloseAimNoticeCopyTests {
    @Test func theNoticeForAPressAimedAtWhatJustClosedHoldsAfterAWorkspacesCloseToo() {
        let shown = RefusalStrings.closeAimedAtClosedPane
        #expect(!shown.localizedCaseInsensitiveContains("pane"), "after a workspace's close no pane of the shown workspace closed: \(shown)")
        #expect(shown.localizedCaseInsensitiveContains("press again"), "the notice still says what to do: \(shown)")
    }
}
