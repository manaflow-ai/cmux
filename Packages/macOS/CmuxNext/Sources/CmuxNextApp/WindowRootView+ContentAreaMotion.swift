import AppKit
import CmuxNextDesign
import CmuxNextLayout
import CmuxNextSidebar

extension WindowRootView {
    var rightDockMotion: RightDockMotion { contentMotion.rightDock }
    var isContentAreaInMotion: Bool { sidebar.isWidthAnimating || contentHost.clipsSlidingDock }

    func wireContentAreaMotion() {
        sidebar.onWidthMotionChange = { [weak self] _ in self?.updateContentAreaMotion() }
    }

    func syncRightDockMotion() {
        let active = rightDockMotion.animation.isRunning
        guard contentHost.clipsSlidingDock != active else { return }
        contentHost.clipsSlidingDock = active
        updateContentAreaMotion()
    }

    private func updateContentAreaMotion() {
        contentMotion.update(active: isContentAreaInMotion, in: self, excluding: sidebar)
    }

    /// A workspace switched in mid-slide should also hold costly resizes until landing.
    func notifyContentAreaMotionIfActive(for view: NSView) {
        guard isContentAreaInMotion, let root = (view as? WorkspaceContentView)?.layoutView as? LayoutRootView else { return }
        contentMotion.include(root)
    }
}

extension WindowController {
    func keepsWorkspaceViewVisible(_ view: NSView) -> Bool {
        guard content != nil else { return false }
        if let right = state.docks.dock(at: .right), right.hidden,
           parked[right.workspace]?.contentView === view, !view.isHidden, view.superview === root.contentHost { return true }
        let visibleDocks = LayoutTunables.dockedWorkspaces.value ? state.docks.visible : []
        let multiIDs = SidebarTunables.multiViewOn ? (state.viewSet?.ids ?? []) : []
        guard !visibleDocks.isEmpty || !multiIDs.isEmpty else { return false }
        var kept = Set(visibleDocks.map(\.workspace) + multiIDs)
        if !visibleDocks.isEmpty, let stage = state.stageWorkspaceID { kept.insert(stage) }
        return kept.contains { id in parked[id]?.contentView === view || (content?.workspace.id == id && content?.contentView === view) }
    }
}
