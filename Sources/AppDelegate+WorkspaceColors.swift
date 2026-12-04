import Foundation
import CmuxSettings

extension Notification.Name {
    /// Posted by a workspace whose color changed; `userInfo[GhosttyNotificationKey.tabId]` is its id.
    static let workspaceColorDidChange = Notification.Name("cmux.workspaceColorDidChange")
}

extension AppDelegate {
    /// The color each of `tabIds` shows in the sidebar, as a hex string; workspaces without a
    /// color, and ids no window holds, are left out.
    ///
    /// One pass over each window's workspaces, so a render with many notifications costs the
    /// same as one with a single notification.
    func workspaceColorHexByTabId(for tabIds: Set<UUID>) -> [UUID: String] {
        guard !tabIds.isEmpty else { return [:] }
        var colors: [UUID: String] = [:]
        var found: Set<UUID> = []

        let originColorsKey = SettingCatalog().betaFeatures.remoteTmuxOriginColors
        let originColorsEnabled =
            Bool.decodeFromUserDefaults(UserDefaults.standard.object(forKey: originColorsKey.userDefaultsKey))
            ?? originColorsKey.defaultValue
        let mirrorDestinations = originColorsEnabled
            ? remoteTmuxController.hostDestinationsByWorkspaceId()
            : [:]

        func effectiveColor(for workspace: Workspace) -> String? {
            // A manually selected color always wins over the beta origin tint, matching the
            // sidebar snapshot factory's presentation rule.
            if let customColor = workspace.customColor { return customColor }
            guard originColorsEnabled else { return nil }
            let destination = workspace.remoteConfiguration?.destination
                ?? (workspace.isRemoteTmuxMirror ? mirrorDestinations[workspace.id] : nil)
            guard let destination, !destination.isEmpty else { return nil }
            return remoteTmuxController.hostColorRegistry.colorHex(for: destination)
        }

        func collect(from manager: TabManager) {
            for tab in manager.tabs where tabIds.contains(tab.id) && found.insert(tab.id).inserted {
                if let hex = effectiveColor(for: tab) { colors[tab.id] = hex }
            }
        }

        for snapshot in mainWindowRouteSnapshots() {
            collect(from: snapshot.tabManager)
            if found.count == tabIds.count { return colors }
        }
        if let tabManager { collect(from: tabManager) }
        return colors
    }
}
