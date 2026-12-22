import Foundation
import Testing
@testable import CmuxMobileTerminal

/// Where the terminal offers Jump to bottom (`devswitch.terminal.jump`) and its new-output count.
@Suite struct TerminalJumpStyleTests {
    @Test func missingOrUnknownValueIsShipped() {
        #expect(TerminalJumpStyle(stored: nil) == .shipped)
        #expect(TerminalJumpStyle(stored: "pill") == .shipped)
        for style in TerminalJumpStyle.allCases { #expect(TerminalJumpStyle(stored: style.rawValue) == style) }
    }

    @Test func nothingIsDrawnOverASelection() {
        for style in TerminalJumpStyle.allCases {
            #expect(style.overlay(keyRowShown: true, selecting: true) == nil)
            #expect(style.overlay(keyRowShown: false, selecting: true) == nil)
        }
    }

    @Test func theKeyFallsBackToTheCornerWithoutItsRow() {
        #expect(TerminalJumpStyle.key.overlay(keyRowShown: true, selecting: false) == nil)
        #expect(TerminalJumpStyle.key.overlay(keyRowShown: false, selecting: false) == .corner)
        #expect(TerminalJumpStyle.row.overlay(keyRowShown: false, selecting: false) == nil)
    }

    @Test func onlyAHardFlickDownInItsOwnStyleRunsToTheBottom() {
        #expect(TerminalJumpStyle.flickRunsToBottom(style: .flick, scrolledUp: true, speed: 4))
        #expect(!TerminalJumpStyle.flickRunsToBottom(style: .flick, scrolledUp: true, speed: 1.5))
        #expect(!TerminalJumpStyle.flickRunsToBottom(style: .flick, scrolledUp: true, speed: -4))
        #expect(!TerminalJumpStyle.flickRunsToBottom(style: .flick, scrolledUp: false, speed: 4))
        #expect(!TerminalJumpStyle.flickRunsToBottom(style: .key, scrolledUp: true, speed: 4))
    }

    @Test func theBadgeCountsOnlyNewRowsBelowAReader() {
        var badge = TerminalJumpBadge()
        badge.grew(by: 5, scrolledUp: false, rebuilding: false)
        #expect(badge.label == nil)
        badge.grew(by: 5, scrolledUp: true, rebuilding: false)
        badge.grew(by: 2000, scrolledUp: true, rebuilding: true)  // older rows, above
        badge.grew(by: -3, scrolledUp: true, rebuilding: false)  // a prune or a redraw
        #expect(badge.label == "5")
        badge.grew(by: 95, scrolledUp: true, rebuilding: false)
        #expect(badge.label == "99+")
        badge.grew(by: 1, scrolledUp: false, rebuilding: false)
        #expect(badge.label == nil)
    }
}
