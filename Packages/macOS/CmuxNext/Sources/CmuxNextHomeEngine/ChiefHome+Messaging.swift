public import CmuxNextAgentPane
import CmuxNextCompat
import Foundation

nonisolated extension ChiefHome {
    /// Configure only the daemon this app owns. A shared daemon already hosts the Chief inbox.
    public func configureAgentMessaging(_ app: inout AcpmuxEnvironment, ownsDaemon: Bool) {
        if usesAppAcpmux {
            app.childEnvironment[AcpmuxEnvironment.chiefMuxHomeKey] = muxHome.path
        } else if ownsDaemon {
            app.childEnvironment["ACPMUX_CHIEF_BUS_SOCKET"] = AcpmuxEnvironment.socketPath(home: acpmuxHome)
        }
    }

    /// The reverse address uses the app's original build and environment, before Home selects
    /// its private daemon. Both endpoints must agree on this pairing to exchange messages.
    func agentBus(appBuild: BuildIdentity?, bin: URL?, appEnvironment: [String: String], chiefEnvironment: [String: String]) -> AcpmuxEnvironment? {
        var bus = AcpmuxEnvironment.resolve(build: usesAppAcpmux ? appBuild : nil, bundledBinDirectory: bin, environment: chiefEnvironment)
        if !usesAppAcpmux, let app = AcpmuxEnvironment.resolve(build: appBuild, bundledBinDirectory: bin, environment: appEnvironment) {
            bus?.childEnvironment["ACPMUX_APP_BUS_SOCKET"] = app.socketPath
        }
        return bus
    }
}
