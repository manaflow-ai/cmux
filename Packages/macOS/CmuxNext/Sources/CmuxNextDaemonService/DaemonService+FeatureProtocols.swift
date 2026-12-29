public import CmuxNextCompat
public import CmuxNextDaemon

extension DaemonRecovery: DaemonRecovering {
    public var refusalCopy: DaemonRecoveryRefusalCopy {
        ({ RefusalStrings.diskFull }, { RefusalStrings.daemonRestoreTimedOut }, { RefusalStrings.restartToUpdateDaemon }, RefusalStrings.restoringSessions(waitedMs:), RefusalStrings.describe)
    }
}
