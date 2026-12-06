public import CmuxNextActions
public import CmuxNextDaemon

extension DaemonService {
    /// Sets the own color of each of `tabs` (nil clears it; tab-color-v1, a palette token): each tab shows it on this
    /// turn through a store intent, and its record settles it. One effect, so the menu on a tab selection colors
    /// every selected tab, as Pin pins them.
    public func setTabColors(_ tabs: [TabModel], _ color: String?) -> ActionEffect {
        let update = color.map(FieldUpdate.set) ?? .clear
        let sends = tabs.compactMap { tab in
            tab.resourceID.map { resource in
                intentSender("tab.update", .setTabColor(surface: tab.surface, color: color)) {
                    try await $0.state.updateTabRecord(resource, color: update)
                }
            }
        }
        return .applied(ActionConfirmation(send: {
            var failure: ActionWorkFailure?
            for send in sends { failure = await send() ?? failure }
            return failure
        }))
    }
}
