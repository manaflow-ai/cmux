public import AppKit
public import CmuxNextDesign

extension RemoteLayerPaneView: PaneMoreMenuContributing {
    public func paneMoreMenuItems() -> [NSMenuItem] {
        guard let runtime = session?.runtime, case .launch = runtime.source,
              let enabled = runtime.handle?.standing.openAtLaunch else { return [] }
        let item = NSMenuItem(title: RemoteLayerStrings.openAtLaunch, action: #selector(toggleOpenAtLaunch(_:)), keyEquivalent: "")
        item.target = self
        item.state = enabled ? .on : .off
        return [item]
    }

    @objc private func toggleOpenAtLaunch(_ sender: NSMenuItem) {
        guard let runtime = session?.runtime, let owner = runtime.owner, let id = runtime.helperID,
              let event = NSApp.currentEvent, owner.prompt.isPersonEvent(event),
              let enabled = runtime.handle?.standing.openAtLaunch else { return }
        runtime.handle?.standing.openAtLaunch = !enabled
        runtime.supervising = !enabled
        // task-owner: persist this person's choice even if the tab closes immediately.
        Task { [approvals = owner.approvals] in await approvals.setOpenAtLaunch(id, to: !enabled) }
    }
}
