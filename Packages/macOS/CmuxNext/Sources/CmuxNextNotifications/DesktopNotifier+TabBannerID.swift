extension DesktopNotifier {
    /// The banner id of daemon notification `notification`: `cmux-notification-<n>.d<pid>`, plus
    /// `@<machine>` for another machine's. Daemon notification ids count from 1 in each daemon, and
    /// every copy of the app under one bundle id shares one Notification Center, so a second copy
    /// (another walk's Nightly on a runner account, a `cmux app try` copy beside the Nightly) posting
    /// or withdrawing the same bare id replaced or removed this one's banner. The daemon's pid is
    /// stable for the daemon's life, so the id survives an app relaunch (a click on a banner the old
    /// launch posted still reaches its tab), and two daemons running at once never share it.
    /// `daemonPID` nil or 0 (not connected yet, a stand-in daemon, or another machine's): the bare id, as before.
    package nonisolated static func tabBannerID(_ notification: UInt64, daemonPID: Int32?, machine: String? = nil) -> String {
        tabBannerPrefix + String(notification) + (daemonPID.flatMap { $0 > 0 ? ".d\($0)" : nil } ?? "") + (machine.map { "@\($0)" } ?? "")
    }
}
