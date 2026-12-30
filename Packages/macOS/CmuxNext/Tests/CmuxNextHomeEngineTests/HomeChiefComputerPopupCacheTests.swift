import AppKit
@testable import CmuxNextHomeEngine
import Testing

@MainActor
struct HomeChiefComputerPopupCacheTests {
    @Test func skipsRedundantInputQueueUpdatesWhenPopupStateUnchanged() {
        let popup = HomeChiefComputerPopup(frame: .zero)

        popup.update()
        #expect(popup.inputApplyCount == 1)

        popup.update()
        #expect(popup.inputApplyCount == 1)

        popup.follow(working: true)
        #expect(popup.inputApplyCount == 1)

        popup.follow(working: false)
        #expect(popup.inputApplyCount == 1)
    }
}
