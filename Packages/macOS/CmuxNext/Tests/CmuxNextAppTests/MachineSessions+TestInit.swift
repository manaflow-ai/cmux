@testable import CmuxNextApp
import CmuxNextCloud
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextRemote
import CmuxNextWakeups
import Foundation

// Machine sessions as tests made them before they took the app's sidebar row changes (`rows:`): their stores' row
// changes nobody hears. The app has no such init, so a machine it adds cannot miss its sink (`AppServices.rowChanges`).

extension CloudMachineSession {
    convenience init(machine: CloudMachine, appLink: CloudLinkSession, localIdentity: @escaping @MainActor () -> DaemonIdentity?, mainWork: MainWorkScheduler) {
        self.init(machine: machine, appLink: appLink, localIdentity: localIdentity, mainWork: mainWork, rows: WorkspaceRowChanges())
    }
}

extension SSHMachineSession {
    convenience init(host: SSHHost, binary: URL, paths: SSHPaths, environment: @escaping @Sendable () async -> [String: String], machineID: String? = nil, mainWork: MainWorkScheduler) {
        self.init(host: host, binary: binary, paths: paths, environment: environment, machineID: machineID, mainWork: mainWork, rows: WorkspaceRowChanges())
    }
}

extension ServerMachineSession {
    convenience init(reach: ServerReach, binary: URL?, paths: SSHPaths, environment: @escaping @Sendable () async -> [String: String],
                     localIdentity: @escaping @MainActor () -> DaemonIdentity?, cli: URL? = nil, mainWork: MainWorkScheduler) {
        self.init(reach: reach, binary: binary, paths: paths, environment: environment, localIdentity: localIdentity, cli: cli, mainWork: mainWork, rows: WorkspaceRowChanges())
    }
}
