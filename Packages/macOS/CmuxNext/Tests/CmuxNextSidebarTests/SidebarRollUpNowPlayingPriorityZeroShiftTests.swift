import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import QuartzCore
import Testing

@MainActor
struct SidebarRollUpNowPlayingPriorityZeroShiftTests {
    @Test func priorityBellDotDisablesImplicitCoreAnimationActions() {
        let sidebar = SidebarView(model: SidebarModel(sections: []), design: DesignSettings())
        for key in ["bounds", "position", "hidden", "backgroundColor", "cornerRadius"] {
            #expect(sidebar.priorityBellDot.action(forKey: key) is NSNull, "priorityBellDot should disable implicit action for \(key)")
        }
    }

    @Test func treeRollUpDotsDisableImplicitCoreAnimationActions() throws {
        let view = SidebarTreeRollUpView(frame: NSRect(x: 0, y: 0, width: 120, height: 22))
        let dots = try #require(view.layer?.sublayers?.filter { $0.delegate == nil })
        #expect(dots.count == SidebarTreeRollUpView.drawnStates.count)
        for dot in dots {
            for key in ["bounds", "position", "hidden", "backgroundColor", "cornerRadius"] {
                #expect(dot.action(forKey: key) is NSNull, "SidebarTreeRollUpView dot should disable implicit action for \(key)")
            }
        }
        view.configure(SidebarTreeRollUp(blocked: 1, failed: 0))
        for dot in dots {
            #expect(dot.animationKeys() ?? [] == [])
        }
    }

    @Test func nowPlayingLevelBarsDisableImplicitGeometryAndColorActions() throws {
        let view = SidebarNowPlayingLevels(frame: NSRect(x: 0, y: 0, width: 13, height: 14))
        let bars = try #require(view.layer?.sublayers)
        #expect(bars.count == SidebarNowPlayingLevels.rest.count)
        for bar in bars {
            for key in ["bounds", "position", "backgroundColor", "cornerRadius"] {
                #expect(bar.action(forKey: key) is NSNull, "SidebarNowPlayingLevels bar should disable implicit action for \(key)")
            }
        }
        view.applyColors()
        for bar in bars {
            #expect(bar.animationKeys() ?? [] == [])
        }
    }
}
