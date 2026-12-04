@testable import CmuxNextApp
@testable import CmuxNextSidebar
import Testing

extension WindowController {
    /// Brings the window's sidebar to rest in this turn, with no wait for a display frame or a pass's paced hop: every
    /// pass runs (`SidebarSameTurn.syncNow`: a pass whose observation fired runs tracked and arms again), and the row
    /// feed's flush and listing check that wait for the next frame run now (`SidebarRowFeed.settleNow`), again until
    /// neither has work left. A wake count taken after it does not depend on how many display frames ran before: each
    /// sidebar tracking is armed, so the next change wakes it in the turn of the change. A bounded number of rounds,
    /// never a wait for time.
    func settleSidebar() {
        for _ in 0..<8 {
            sidebar.sameTurn.syncNow(rows: true)
            let ran = sidebar.rowFeed.settleNow()
            if !ran, sidebar.sameTurn.isAtRest { return }
        }
        Issue.record("the window's sidebar did not come to rest in 8 rounds (its passes or its row feed keep changing)")
    }
}
