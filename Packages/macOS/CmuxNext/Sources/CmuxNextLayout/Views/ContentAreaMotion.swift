public import AppKit
import CmuxNextDesign

/// Hold terminal grid changes until all window chrome has stopped moving.
@MainActor
public final class ContentAreaMotion {
    public init() {}
    public let rightDock = RightDockMotion()
    private let roots = NSHashTable<LayoutRootView>.weakObjects()

    public func include(_ root: LayoutRootView) {
        guard !roots.contains(root) else { return }
        roots.add(root)
        root.contentAreaMotionDidChange(active: true)
    }

    public func update(active: Bool, in windowRoot: NSView, excluding sidebar: NSView) {
        if active {
            var pending = windowRoot.subviews
            while let view = pending.popLast() {
                guard !view.isHidden, view !== sidebar else { continue }
                if let root = view as? LayoutRootView { include(root); continue }
                pending.append(contentsOf: view.subviews)
            }
            return
        }
        // Flush the final sizes before terminals read their grids. Ending motion can
        // bring previously offscreen panes back into the viewport for one last layout.
        windowRoot.layoutSubtreeIfNeeded()
        let held = roots.allObjects
        roots.removeAllObjects()
        for root in held { root.contentAreaMotionDidChange(active: false) }
        if !held.isEmpty { windowRoot.layoutSubtreeIfNeeded() }
        windowRoot.notifyPaneMotionSettled()
    }
}
