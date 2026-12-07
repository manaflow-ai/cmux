import CmuxNextCompat
public import CmuxNextWakeups

#if DEBUG
extension DaemonService {
    /// A service whose store's row changes nobody hears: tests. A Release build has no such init, so a machine the
    /// app makes cannot miss the app's sink.
    public convenience init(machineID: String = "local", echoesPlacementShift: Bool = false, mainWork: MainWorkScheduler) {
        self.init(machineID: machineID, echoesPlacementShift: echoesPlacementShift, mainWork: mainWork, rows: WorkspaceRowChanges())
    }
}
#endif
