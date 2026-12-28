public import AppKit
import CmuxNextActions
public import CmuxNextDesign

extension RemoteLayerPaneView: PaneMoreMenuContributing {
    public func paneMoreMenuItems() -> [NSMenuItem] {
        guard let runtime = session?.runtime, case .launch = runtime.source,
              let enabled = runtime.handle?.standing.openAtLaunch else { return [] }
        let id: ActionID = "helper.toggleOpenAtLaunch"
        launchMenuActions.register(Action(id: id, title: RemoteLayerStrings.openAtLaunch) { [weak self] in
            self?.toggleOpenAtLaunch()
        })
        guard let item = launchMenuActions.makeMenuItem(for: id) else { return [] }
        item.state = enabled ? .on : .off
        return [item]
    }

    private func toggleOpenAtLaunch() {
        guard let runtime = session?.runtime, let owner = runtime.owner, let id = runtime.helperID,
              let event = NSApp.currentEvent, owner.prompt.isPersonEvent(event),
              let enabled = runtime.handle?.standing.openAtLaunch else { return }
        runtime.handle?.standing.openAtLaunch = !enabled
        runtime.supervising = !enabled
        // task-owner: persist this person's choice even if the tab closes immediately.
        Task { [approvals = owner.approvals] in await approvals.setOpenAtLaunch(id, to: !enabled) }
    }
}
