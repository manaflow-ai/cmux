package import CmuxNextAgentPane
package import CmuxNextCompat
import CmuxNextControl
import CmuxNextHomeEngine
package import Foundation

@MainActor
package struct AgentTabPaneSource {
    package init() {}
    /// The agent pane page and its acpmux host. Release loads only the
    /// bundled page; the dev server is for Debug and tagged builds
    /// (webviews/src/agent-session/acpmux/README.md). The page never opens a
    /// socket to acpmux: the host does (AgentPaneTransport), always with the
    /// bundled pane's origin, so even a dev server page reaches LocalApp and
    /// the app starts the daemon with no dev origin and no `--dev`
    /// (``AcpmuxEnvironment/resolve(build:bundledBinDirectory:environment:userHome:uid:isExecutable:launchEnvironment:)``). Only the
    /// browser dev slot, with no host, still needs both (dev-slot.sh). `daemons`: the app's local daemons.
    package static func resolvePane(
        build: BuildIdentity?, environment: [String: String], showcase: Bool, daemons: AcpmuxLocalDaemons,
        peerApprover: AgentPanePeerApprover?, secondCopy: Bool, platformOrigin: URL?
    )
        -> (source: AgentPaneSource?, host: any AgentPaneHostProviding) {
        #if DEBUG
        let allowsDevServer = true
        #else
        let allowsDevServer = false
        #endif
        let source = AgentPaneSource.resolve(
            environment: environment, bundledPage: AgentPaneView.bundledPage, allowsDevServer: allowsDevServer
        )
        if showcase || environment["CMUX_NEXT_AGENT_PANE_MOCK"] == "1" {
            return (source, MockAgentPaneHost())
        }
        let bin = Bundle.main.resourceURL?.appendingPathComponent("bin", isDirectory: true)
        let launch = LaunchIdentity.current()
        // NIGHTLY's Chief presets read the Chief home from the daemon's own environment.
        let chief = ChiefHome.resolve(tag: build?.tag, environment: environment)
        let chiefMuxHome = chief.usesAppAcpmux ? chief.muxHome.path : nil
        // A DEV build with `CMUX_NEXT_ACPMUX_ATTACH` reads that home's daemon, as a second copy reads its build's (`forSecondCopy`);
        // its host never starts, upgrades or hands that daemon off (``AcpmuxEnvironment/isAttached``).
        let attach = AcpmuxEnvironment.attachHome(build: build, environment: environment)
        let resolve: @Sendable () -> AcpmuxEnvironment? = {
            AcpmuxEnvironment.resolve(build: build, bundledBinDirectory: bin, environment: environment,
                                      launchEnvironment: launch.terminalEnvironment).map { own in
                var resolved = attach.map { own.attached(to: $0) } ?? (secondCopy ? own.forSecondCopy(build: build) : own)
                // LaunchIdentity predates Cloud bootstrap. Only the resolved runtime knows this launch's platform.
                resolved.selectPlatform(platformOrigin)
                if let chiefMuxHome { resolved.childEnvironment[AcpmuxEnvironment.chiefMuxHomeKey] = chiefMuxHome }
                return resolved
            }
        }
        let host = AcpmuxHost(daemons: daemons, resolve: resolve, peerApprover: peerApprover)
        return (source, host)
    }
}
