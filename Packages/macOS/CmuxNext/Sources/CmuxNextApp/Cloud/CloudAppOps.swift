import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextDaemon

extension CloudAppLinks {
    /// Runs Cloud app ops on `local`'s current connection (``CloudAppOpRunner``).
    static func ops(local: DaemonService) -> CloudAppOp { CloudAppOpRunner { await local.connection }.op }
}
