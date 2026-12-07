import CmuxNextCompat

#if DEBUG
extension DaemonStore {
    /// A store whose row changes nobody hears: tests and previews. A Release build has no such init, so a store the
    /// app makes cannot miss the app's sink.
    public convenience init() { self.init(rows: WorkspaceRowChanges()) }
}
#endif
