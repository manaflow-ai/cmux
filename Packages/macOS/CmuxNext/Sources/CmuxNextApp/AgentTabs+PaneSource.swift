import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextHomeEngine
import Foundation

/// The agent tabs' pane page and acpmux host (outside AgentTabStore, which is at its size limit).
@MainActor struct AgentTabPaneSource {
    static func resolvePane(build: BuildIdentity?, environment: [String: String], showcase: Bool, daemons: AcpmuxLocalDaemons,
                            peerApprover: AgentPanePeerApprover?, secondCopy: Bool, platformOrigin: URL?)
        -> (source: AgentPaneSource?, host: any AgentPaneHostProviding) {
        AgentPaneSource.resolvePane(build: build, environment: environment, showcase: showcase, daemons: daemons,
                                    peerApprover: peerApprover, secondCopy: secondCopy, platformOrigin: platformOrigin) {
            // NIGHTLY's Chief presets read the Chief home from the daemon's own environment.
            let chief = ChiefHome.resolve(tag: build?.tag, environment: environment)
            return chief.usesAppAcpmux ? chief.muxHome.path : nil
        }
    }
}
