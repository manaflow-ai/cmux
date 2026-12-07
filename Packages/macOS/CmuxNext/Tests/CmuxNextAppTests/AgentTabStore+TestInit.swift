import CmuxNextActions
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextCompat
import CmuxNextSettings
import Foundation

/// The store as tests made it before it took the app's sidebar row changes (`rows:`): a test's store gets row
/// changes nobody hears. The app has no such init, so it cannot make a store without its own.
extension AgentTabStore {
    convenience init(build: BuildIdentity?, registry: ActionRegistry, environment: [String: String] = ProcessInfo.processInfo.environment,
                     showcase: Bool = false, linkScheme: String? = nil, settings: SettingsController? = nil,
                     paneShared: AgentPaneShared = AgentPaneShared(), attentionTabs: AgentPaneAttentionTabs? = nil,
                     defaults: UserDefaults = .standard, daemons: AcpmuxLocalDaemons = AcpmuxLocalDaemons(),
                     updates: DaemonUpdates? = nil, peerApprover: AgentPanePeerApprover? = nil, secondCopy: Bool = false) {
        self.init(build: build, registry: registry, environment: environment, showcase: showcase, linkScheme: linkScheme,
                  settings: settings, paneShared: paneShared, attentionTabs: attentionTabs, defaults: defaults, daemons: daemons,
                  updates: updates, peerApprover: peerApprover, secondCopy: secondCopy, rows: WorkspaceRowChanges())
    }
}
