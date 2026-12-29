import AppKit
import QuartzCore
import Testing
@testable import CmuxNextSidebar

@MainActor
@Suite("Sidebar sublayer implicit actions (wave 34)")
struct SidebarSublayerImplicitActionsWave34Tests {
    @Test func workspaceRowProgressLayersDisableImplicitActions() {
        let row = WorkspaceRowView(key: .workspace(WorkspaceID("w1")))
        for layer in [row.progressTrack, row.progressFill] {
            for key in ["bounds", "position", "cornerRadius", "hidden", "backgroundColor"] {
                #expect(layer.actions?[key] is NSNull, "expected NSNull action entry for \(key)")
                #expect(layer.action(forKey: key) == nil, "expected nil resolved action for \(key)")
            }
        }
    }

    @Test func priorityRowUnreadDotDisablesImplicitActions() {
        let entry = SidebarPriorityEntry(id: "p1", title: "Priority", state: .needsYou, unread: true)
        let row = SidebarPriorityRowView(entry: entry, now: Date())
        for key in ["bounds", "position", "cornerRadius", "hidden", "backgroundColor"] {
            #expect(row.unreadDot.actions?[key] is NSNull, "expected NSNull action entry for \(key)")
            #expect(row.unreadDot.action(forKey: key) == nil, "expected nil resolved action for \(key)")
        }
    }

    @Test func spaceComposerIconDashDisablesImplicitActions() {
        let view = SpaceComposerView(frame: NSRect(x: 0, y: 0, width: 260, height: 320))
        for key in ["bounds", "position", "path", "strokeColor"] {
            #expect(view.iconDash.actions?[key] is NSNull, "expected NSNull action entry for \(key)")
            #expect(view.iconDash.action(forKey: key) == nil, "expected nil resolved action for \(key)")
        }
    }
}
