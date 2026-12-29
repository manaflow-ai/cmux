import AppKit
@testable import CmuxNextSidebar
import QuartzCore
import Testing

@MainActor @Suite struct SidebarRollUpAndNowPlayingActionsTests {
    @Test func treeRollUpDotsDisableImplicitActions() {
        let view = SidebarTreeRollUpView(frame: NSRect(x: 0, y: 0, width: 80, height: 20))
        #expect(!view.chips.isEmpty)
        for chip in view.chips {
            for key in ["bounds", "position", "cornerRadius", "backgroundColor", "hidden"] {
                #expect(chip.dot.actions?[key] is NSNull)
                #expect(chip.dot.action(forKey: key) == nil)
            }
        }
    }

    @Test func nowPlayingLevelBarsDisableImplicitActions() {
        let view = SidebarNowPlayingLevels(frame: NSRect(x: 0, y: 0, width: 13, height: 12))
        #expect(view.bars.count == 3)
        for bar in view.bars {
            for key in ["bounds", "position", "cornerRadius", "backgroundColor"] {
                #expect(bar.actions?[key] is NSNull)
                #expect(bar.action(forKey: key) == nil)
            }
        }
    }
}
