public import CmuxNextAgentPane
public import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDesign
public import CmuxNextDaemonService
public import CmuxNextMobile
public import CmuxNextSettings
public import Foundation

extension IPhoneHostService {
    /// Local build state root for mobile host persistence.
    /// Direct LAN/Tailscale mobile pairing now runs through `AgentServerHost.mintPairingLink()`.
    public nonisolated static func stateRoot(applicationSupport: URL, bundleID: String?,
                                             build: BuildIdentity = BuildStatePaths.current.build) -> URL {
        applicationSupport.appendingPathComponent(build.stateFolderName(for: bundleID) ?? "com.cmuxterm.app.next", isDirectory: true)
    }
}
