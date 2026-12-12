import AppKit
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// A row the daemon does not list yet (a workspace still being created, a chat moving to another machine, a titled
/// placeholder) is never interactive: under the pointer it draws no hover ground, no ⋮ and no pin. Its ✕ still showed,
/// alone, on the row under a resting pointer while new rows pushed the list down: a state that is neither a row at rest
/// nor a hovered one. The ✕ of such a row closed nothing either (the close finds no workspace to close).
@MainActor @Suite(.serialized, .closesItsWindows)
struct SidebarPendingRowHoverTests {
    private func row(_ state: SidebarRowState) -> (WorkspaceRowView, NSWindow) {
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 220, height: 28), styleMask: .borderless,
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let ws = SidebarWorkspace(id: WorkspaceID("w"), title: "Workspace w", rowState: state)
        let content = SidebarLayoutOptions().rowContent(ws, machine: nil)
        let row = SidebarRow(key: .workspace(ws.id), y: 0, height: 28, section: .pinned, group: nil, siblingIndex: 0,
                             parentIndex: nil, isLastInGroup: false, isCollapsed: false, childCount: 0, groupColor: nil,
                             content: content)
        let view = WorkspaceRowView(key: row.key)
        window.contentView?.addSubview(view)
        view.frame = NSRect(x: 0, y: 0, width: 220, height: 28)
        view.configure(ws, row: row, badgeStyle: .corner)
        view.onClose = {}
        view.onMore = {}
        view.isHovered = true
        view.layoutSubtreeIfNeeded()
        return (view, window)
    }

    private func drawn(_ control: NSView?) -> Bool { control.map { !$0.isHidden && $0.alphaValue > 0 } ?? false }

    @Test(arguments: [SidebarRowState.creating, .moving, .placeholder])
    func aHoveredPendingRowShowsNoControlAlone(_ state: SidebarRowState) {
        let (view, window) = row(state)
        defer { window.close() }
        #expect(!drawn(view.closeSlot.made), "a hovered \(state) row draws its ✕")
        #expect(!drawn(view.moreSlot.made), "a hovered \(state) row draws its ⋮")
    }

    @Test func aHoveredLiveRowStillShowsItsCloseAndMenu() {
        let (view, window) = row(.live)
        defer { window.close() }
        #expect(drawn(view.closeSlot.made) && drawn(view.moreSlot.made), "a hovered live row lost its ✕ or ⋮")
    }
}
