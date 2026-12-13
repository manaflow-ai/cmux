import CmuxNextAgentPane
import CmuxNextMobile
import Foundation

extension MobileHostLaunch {
    /// hostd's launch for `account`: the app's daemon, chat roots, agent tab host, its own Chief and its acpmux.
    @MainActor
    static func iPhoneHost(_ dependencies: IPhoneHostService.Dependencies, executable: URL, account: IPhoneHostService.Account,
                           deviceID: String, deviceName: String, daemonSocket: String,
                           chief: IPhoneHostService.ChiefPlacement?) -> MobileHostLaunch {
        var launch = MobileHostLaunch(
            executable: executable, baseURL: dependencies.baseURL, teamID: account.teamID, userID: account.userID,
            deviceID: deviceID, deviceName: deviceName, daemonSocket: daemonSocket,
            stateDirectory: dependencies.stateDirectory, fileRoots: dependencies.fileRoots(),
            stackProjectID: dependencies.stackProjectID, agentTabHost: dependencies.agentTabHost())
        launch.browserHosts = dependencies.browserHosts != nil
        launch.surfaceHosts = dependencies.surfaceHosts != nil
        launch.simulatorSurfaces = dependencies.surfaceHosts?.streamsSimulators ?? false
        launch.chiefSession = chief?.session
        launch.chiefSocket = chief?.socket
        launch.appAcpmuxSocket = dependencies.acpmuxEnvironment?.socketPath
        launch.buildSpace = dependencies.buildSpace.space
        launch.standbyDirectory = dependencies.standby.directory
        return launch
    }
}
