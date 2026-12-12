/// What a terminal's view is told of its tab's life in the daemon's tree (the app's terminal link watch).
///
/// A dead tab's view is told that its process ended, and told when the tab runs again. A kept tab the
/// app restarts is the exception. A parked tab (`relaunch.onShow`) is dead in the tree until its first
/// show starts its shell, and still dead for the frames between that start and the tree's change,
/// while the daemon already answers its view's attach with the new shell. A view told "ended" in those
/// frames dropped that link and said the terminal was lost until the tree caught up. So a dead tab in
/// restart is not ended to its view. One whose restart failed is, and a view once told stays told
/// until the tab runs.
public struct TerminalViewLife: Equatable, Sendable {
    /// What to tell the view after a change of its tab's record.
    public enum Step: Equatable, Sendable {
        /// Nothing new for the view.
        case same
        /// The process ended: the view keeps the last screen and says how it ended, with Restart.
        case ended
        /// A tab the view was told had ended runs again: the view attaches for a fresh replay.
        case revived
        /// A dead tab in restart, not ended to its view: the daemon's answer to the view's attach,
        /// or the tree's change, brings it on. Nothing else re-attaches it meanwhile.
        case waits
        /// A tab in restart runs now: an attach the daemon refused meanwhile opens again at once.
        case started
    }

    /// The tab is dead in the tree.
    public private(set) var dead = false
    /// The view was told that the process ended.
    public private(set) var ended = false
    /// The tab is dead and in restart: its view was not told that the process ended. An attach the
    /// session refuses meanwhile reads "Restoring…" to the person, not "Disconnected".
    public var waits: Bool { dead && !ended }

    public init() {}

    /// Takes the tab's record as it is now.
    /// - Parameter restarts: it is a kept tab the app restarts (`DaemonService.restartsKeptTab`,
    ///   what the tab's cell asks); false once that restart failed or was refused.
    public mutating func take(dead nowDead: Bool, restarts: Bool) -> Step {
        let nowEnded = nowDead && (ended || !restarts)
        defer { dead = nowDead; ended = nowEnded }
        if nowEnded { return ended ? .same : .ended }
        if nowDead { return .waits }
        return dead ? (ended ? .revived : .started) : .same
    }
}
