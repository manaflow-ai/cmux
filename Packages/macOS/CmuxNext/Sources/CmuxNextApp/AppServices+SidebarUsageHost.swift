import CmuxNextAgentPane
import CmuxNextSettings
import CmuxNextSidebar
import Foundation

/// The sidebar footer's plan usage readout (CmuxNextSidebar `SidebarUsageFeed`): acpmux's `_acpmux/accounts/usage`, and Settings > Usage.
extension AppServices: SidebarUsageHost {
    func sidebarUsageRead() async -> Data? { try? await AcpmuxEnvironment.resolvedApp(build: environment.build, mock: environment.showcase)?.harness(.accountsUsage) }
    func sidebarUsageOpen() { try? settingsWindow.show(section: SettingsSection(rawValue: "usage") ?? .accounts) }
}
