import CmuxSurfaceCatalogModel
import Foundation

struct CloudTreeFocusedWorkspaceSelection: Equatable {
    let workspaceID: UUID
    let nodeID: String?
}

extension CloudTreeOutlineView {
    /// A terminal rename needs a stable daemon tab placement. A terminal row
    /// with only a legacy workspace hint is not enough, because the same
    /// terminal can have zero or many tab placements.
    static func canRenameTerminal(resource: SurfaceResource, remoteView: SurfaceRemoteView?) -> Bool {
        remoteView != nil || resource.remoteViews?.isEmpty == false
    }

    /// A rename writes a name onto a daemon tab, so a row with no tab has
    /// nothing to write to and must not offer the verb.
    ///
    /// Another Mac is excluded even when the row does have a tab.
    /// `DeviceSurfaceProvider.renameRemoteTab` forwards to the host's terminal
    /// rename verb, which resolves the id with `requireTerminal: true`, so a
    /// browser or display rename there fails with "Terminal surface not found"
    /// after the row has already shown the new name optimistically. Renaming
    /// these on a device needs a host verb that is not terminal-only, which is
    /// its own change.
    ///
    /// There is no all-views fallback the way a terminal pool row has one. A
    /// display open in two workspaces reaches its pool row with no single view
    /// (`CloudTreeNodeBuilder` passes one only when there is exactly one), and
    /// that row is not offered the verb: writing a name to one of two tabs
    /// would be a guess. Naming every view at once is the terminal-only
    /// "Rename All Views" path and is not extended here.
    ///
    /// A port row is not offered the verb even though its placement can carry
    /// a tab. The row renders the forwarded link and falls back to the port
    /// number, never to a name, so a rename would write something no row
    /// shows. Naming ports is its own change, in the row first.
    static func canRenameRemoteView(resource: SurfaceResource, remoteView: SurfaceRemoteView?) -> Bool {
        // The port exclusion above belongs to this predicate, not to whichever
        // caller happens to build the menu: a second caller must not have to
        // re-read the comment to get ports right.
        remoteView != nil
            && !resource.id.machine.isDevice
            && resource.id.forwardedPort == nil
    }
}

extension CloudTreeOutlineView.Coordinator {
    /// Returns the remote workspace row that projects the window's focused
    /// local workspace. The Cloud tree selection is native outline state, so
    /// it must be reconciled from the window selection whenever a newly
    /// created machine or workspace appears in a catalog refresh.
    static func selectedCloudWorkspaceNodeID(
        in nodes: [CloudTreeNode], focusedWorkspaceID: UUID?
    ) -> String? {
        guard let focusedWorkspaceID else { return nil }
        return CloudTreeNodeBuilder.flattened(nodes).first { node in
            guard case .workspace(_, _, _, _, let openIn) = node.kind else { return false }
            return openIn == focusedWorkspaceID
        }?.id
    }

    /// Applies a catalog snapshot and reconciles native selection with focus.
    func update(inputs: CloudTreeBuildInputs, now: Date = .now) {
        guard let nodes = nodeCache.nodes(ifChanged: inputs, now: now) else { return }
        let focusedWorkspaceID = inputs.localWorkspaces.first(where: \.isSelected)?.id
        let resolvedNodeID = Self.selectedCloudWorkspaceNodeID(
            in: nodes, focusedWorkspaceID: focusedWorkspaceID
        )
        let focusedSelection = focusedWorkspaceID.map {
            CloudTreeFocusedWorkspaceSelection(workspaceID: $0, nodeID: resolvedNodeID)
        }
        let focusedSelectionChanged = focusedSelection != lastFocusedCloudWorkspace
        if focusedSelectionChanged {
            lastFocusedCloudWorkspace = focusedSelection
            selectedNodeID = resolvedNodeID
        }
        apply(nodes: CloudTreeCreateActionBuilder.add(to: nodes))
        guard focusedSelectionChanged else { return }
        if let resolvedNodeID {
            selectFocusedCloudWorkspaceRow(resolvedNodeID)
        } else if let outlineView {
            withProgrammaticUpdate { outlineView.deselectAll(nil) }
        }
    }

    /// Selects the focused workspace row, expanding ancestors and scrolling it into view.
    func selectFocusedCloudWorkspaceRow(_ nodeID: String) {
        guard let outlineView,
              let path = CloudTreeNode.path(to: nodeID, in: nodes),
              let node = path.last else { return }
        for ancestor in path.dropLast() where !outlineView.isItemExpanded(ancestor) {
            expansionStore.setExpanded(true, node: ancestor)
            outlineView.expandItem(ancestor)
        }
        let row = outlineView.row(forItem: node)
        guard row >= 0, outlineView.selectedRow != row else { return }
        withProgrammaticUpdate {
            outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        scrollRowFullyIntoView(row, in: outlineView)
    }

}
