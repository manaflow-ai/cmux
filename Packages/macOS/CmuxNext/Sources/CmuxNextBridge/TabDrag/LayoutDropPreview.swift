package import AppKit
package import CmuxNextDesign
package import CmuxNextLayout
package import CmuxNextSidebar
import CmuxNextTabs

/// Owns one drag preview as the pointer moves between layouts, strips and empty Dock pages.
@MainActor
package final class LayoutDropPreview {
    private weak var touched: LayoutRootView?
    private weak var emptyDock: DockEmptyView? {
        didSet { if oldValue !== emptyDock { oldValue?.showDropTarget(false) } }
    }

    package init() {}
    package var dwellDeadline: CFTimeInterval? { touched?.tabDragDwellDeadline }

    package func show(_ page: DockEmptyView) {
        touched?.cancelTabDrag()
        touched = nil
        emptyDock = page
        page.showDropTarget(true)
    }

    package func leaveDock() { emptyDock = nil }

    package func proposal(in layout: LayoutRootView, screenPoint: CGPoint, dragKey: String, removingPane: LayoutPaneID?,
                          joinsFrom: LayoutPaneID?, join: (LayoutPaneID, CGRect) -> TabDropProposal?) -> TabDropProposal? {
        guard let nsWindow = layout.window,
              !layout.bounds.isEmpty else { return nil }
        let local = layout.convert(nsWindow.convertPoint(fromScreen: screenPoint), from: nil)
        let inside = layout.bounds.insetBy(dx: 0.5, dy: 0.5)
        let clamped = CGPoint(x: min(max(local.x, inside.minX), inside.maxX), y: min(max(local.y, inside.minY), inside.maxY))
        let windowPoint = layout.convert(clamped, to: nil)
        if touched !== layout { touched?.cancelTabDrag() }
        touched = layout
        guard let target = layout.updateTabDrag(LayoutTabID(dragKey), locationInWindow: windowPoint, removing: removingPane,
                                                joinsFrom: joinsFrom, edgeDwell: DragTunables.splitDwell.value) else {
            return nil
        }
        // The ghost lands on the rect the layout's preview shows (R47).
        let preview = layout.tabDragHighlightOnScreen ?? CGRect(origin: screenPoint, size: .zero).insetBy(dx: -1, dy: -1)
        switch target {
        case .pane(let pane, .center):
            return join(pane, preview)
        case .pane(let pane, let zone):
            guard let edge = zone.edge else { return nil }
            return TabDropProposal(kind: .newSplit(paneID: pane.rawValue, edge: edge), highlightFrame: preview)
        case .newColumn(let screen, let after):
            return TabDropProposal(kind: .newColumn(screenID: screen.rawValue, afterColumnID: after?.rawValue), highlightFrame: preview)
        case .newDock(let screen, let edge):
            return TabDropProposal(kind: .newDock(screenID: screen.rawValue, edge: edge.rawValue), highlightFrame: preview)
        }
    }

    package func outline(_ screenRect: CGRect, in layout: LayoutRootView) {
        emptyDock = nil
        if touched !== layout { touched?.cancelTabDrag() }
        touched = layout
        layout.showTabDragOutline(screenRect: screenRect)
    }

    /// Hides the preview of a zone the drag cannot take (it draws nothing).
    package func hideOutline() {
        emptyDock = nil
        touched?.hideTabDragHighlight()
    }

    /// Labels the layout's preview: the stay note.
    package func note(_ text: String, refused: Bool) {
        touched?.setTabDragNote(text, refused: refused)
    }

    package func dropExited() {
        emptyDock = nil
        touched?.cancelTabDrag()
        touched = nil
    }

}

extension TabDragPayload {
    /// Tab or group id, for surfaces that key a drag by one string.
    package var dragID: String {
        switch self {
        case .tab(let id, _, _): id
        case .tabGroup(let id, _, _, _): id
        }
    }
}

extension SidebarTabDropHit {
    package func proposal(rootIndex: (DropPosition) -> Int?) -> TabDropProposal {
        let kind: TabDropKind
        switch drop {
        case .intoWorkspace(let id):
            kind = .workspace(id: id.rawValue)
        case .newWorkspace(let section, let group, let index):
            let root = rootIndex(DropPosition(section: section, group: group, index: index))
            kind = .newWorkspace(groupID: group?.rawValue, index: root ?? -1)
        case .intoGroup(let group):
            kind = .newWorkspace(groupID: group.rawValue, index: -1)
        }
        return TabDropProposal(kind: kind, highlightFrame: highlightFrame)
    }
}

extension DockEmptyView {
    package func dropFrame(atScreen point: CGPoint) -> CGRect? {
        guard let window, !isHiddenOrHasHiddenAncestor else { return nil }
        let frame = window.convertToScreen(convert(visibleRect, to: nil))
        return frame.contains(point) ? frame : nil
    }
}
