import CmuxNextMobile
import Foundation

extension IPhoneHostService {
    /// Where this app's Chief owner listens (``Dependencies/chief``).
    public struct ChiefPlacement: Equatable, Sendable {
        /// `ChiefHome.session` of the app's Chief home.
        public var session: String
        /// The owner's socket, once the app is connected to it.
        public var socket: String?

        public init(session: String, socket: String?) {
            self.session = session
            self.socket = socket
        }
    }

    /// hostd's launch for `account`: the app's daemon, chat roots, agent tab host and its own Chief.
    static func launch(_ dependencies: Dependencies, executable: URL, account: Account, deviceID: String,
                       deviceName: String, daemonSocket: String, chief: ChiefPlacement?) -> MobileHostLaunch {
        var launch = MobileHostLaunch(
            executable: executable, baseURL: dependencies.baseURL, teamID: account.teamID, userID: account.userID,
            deviceID: deviceID, deviceName: deviceName, daemonSocket: daemonSocket, stateDirectory: dependencies.stateDirectory,
            fileRoots: dependencies.fileRoots(), stackProjectID: dependencies.stackProjectID,
            agentTabHost: dependencies.agentTabHost(), acpmuxHome: dependencies.acpmuxEnvironment?.home.path)
        launch.deviceKind = dependencies.deviceKind()
        launch.browserHosts = dependencies.browserHosts != nil
        launch.surfaceHosts = dependencies.surfaceHosts != nil
        launch.simulatorSurfaces = dependencies.surfaceHosts?.streamsSimulators ?? false
        launch.macDisplays = dependencies.surfaceHosts?.streamsMacDisplays ?? false
        let switches = dependencies.linkSwitches()
        launch.fastRelayFailover = switches.fastRelayFailover
        launch.warmRelay = switches.warmRelay
        launch.chiefSession = chief?.session
        launch.chiefSocket = chief?.socket
        launch.buildSpace = dependencies.buildSpace.space
        return launch
    }
}
