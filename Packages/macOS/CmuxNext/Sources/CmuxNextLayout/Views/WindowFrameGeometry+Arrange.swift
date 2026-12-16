public import AppKit
public import CmuxNextDesign

extension WindowFrameGeometry {
    /// A standalone panel takes its own edge. A Chief opened inside the Dock shares the Dock's frame and divider.
    @MainActor public func arrangeWindow(in host: MainPaneCardView, views: [String: NSView], docks: WindowDocks, motion: RightDockMotion, stage: String?,
                                         stageFrames: @escaping (CGRect) -> [(id: String, frame: CGRect)]?,
                                         panel: ChiefPanel?, chief: ChiefPanelView?, resize: @escaping (String, Int) -> Void) {
        let slot = panel?.dockWorkspaceID.flatMap { docks.edge(of: $0) == .right ? views[$0] : nil }
        let floating = docks.visible.filter { $0.mode == .overlay }
        for (id, view) in views { view.applyDockedWorkspaceChrome(workspace: id, in: docks) }
        var front = Set(floating.compactMap { views[$0.workspace].map(ObjectIdentifier.init) })
        if panel != nil, let chief { front.insert(ObjectIdentifier(chief)) }
        host.stackFloatingDocks(front: front)
        host.arrangeContent = { [weak host, weak chief] bounds in
            guard let host else { return }
            let standalone = slot == nil ? panel : nil
            let area = standalone.flatMap { chief?.place($0, in: bounds, gap: gap) } ?? CGRect(origin: .zero, size: bounds.size)
            let placement = motion.placement(docks, geometry: self, in: area)
            placement.arrange(views, stageID: stage, stageFrames: stageFrames(placement.stage), host: host,
                              gap: gap, availableWidth: area.width, resize: resize)
            if let slot { chief?.placeInDock(slot.frame) }
        }
    }
}
