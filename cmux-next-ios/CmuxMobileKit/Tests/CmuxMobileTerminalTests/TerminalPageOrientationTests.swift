#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileTerminal

/// Leo, 2026-11-23: "why do we not have a horizontal mode?" The app turns
/// sideways while a terminal page is on screen; the tab grid, the Workspaces
/// list and every other screen stay portrait on a phone.
@MainActor
@Suite struct TerminalPageOrientationTests {
    @Test func turnsWhileAnyPageIsOnScreen() {
        let orientation = TerminalPageOrientation()
        var changes: [Bool] = []
        orientation.onChange = { changes.append($0) }
        let first = UUID(), second = UUID()
        orientation.page(first, shows: true)
        #expect(orientation.isShowing)
        // A swipe to the next terminal tab: the next page is on before the last one leaves.
        orientation.page(second, shows: true)
        orientation.page(first, shows: false)
        #expect(orientation.isShowing)
        // Zoomed out to the grid: portrait again.
        orientation.page(second, shows: false)
        #expect(!orientation.isShowing)
        #expect(changes == [true, false])
    }

    @Test func aPageLeavingTwiceChangesNothing() {
        let orientation = TerminalPageOrientation()
        var changes = 0
        orientation.onChange = { _ in changes += 1 }
        let page = UUID()
        orientation.page(page, shows: false)
        orientation.page(page, shows: true)
        orientation.page(page, shows: true)
        orientation.page(page, shows: false)
        orientation.page(page, shows: false)
        #expect(changes == 2)
    }
}
#endif
