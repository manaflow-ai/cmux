/// A launch's hold on one Home (RFD 0082, ``HomeNativeTranscriptView/launchHold``): the still drops when Home is
/// drawn, Meet Chief included. A launch holds this Home behind its still (``LaunchReveal``) until the host marks it
/// ready: Meet Chief, placed meanwhile, is already in its place when the still drops, so it shows at once rather than
/// rising in from clear under a revealed window (an update relaunch drew an empty Home for the card's fade).
@MainActor
public final class HomeLaunchHold {
    /// Whether a launch still holds this Home: Meet Chief is placed with no rise.
    public private(set) var held = false
    /// What a held launch still waits for before this Home may show, and what shows it (``hold(_:ready:)``).
    private var waits: Set<HomeLaunchWait> = []
    private var ready: () -> Void = {}

    public init() {}

    /// A launch holds a Home still being made (WorkspaceContentController) until its first page is in
    /// (``arrived(_:)`` `.page`, from the host) and Meet Chief settled (`.chief`, from ``ChiefOnboarding``'s
    /// follow: the card placed, or known not to show, once the launch decided; that comes at the end of restore,
    /// after the first page). Then `ready` runs once, the host's ``LaunchReveal`` mark, bounded by its cap.
    /// - Parameters:
    ///   - held: Whether a launch still holds this Home; false (a Home made after launch): `ready` runs at the page.
    ///   - ready: Marks this Home ready.
    public func hold(_ held: Bool, ready: @escaping () -> Void) {
        self.held = held
        waits = held ? [.page, .chief] : [.page]
        self.ready = ready
    }

    /// One of ``hold(_:ready:)``'s waits came; the last one shows this Home.
    public func arrived(_ wait: HomeLaunchWait) {
        guard waits.remove(wait) != nil, waits.isEmpty else { return }
        held = false
        ready()
        ready = {}
    }
}

/// What a launch's Home waits for before it shows (``HomeLaunchHold/hold(_:ready:)``).
public enum HomeLaunchWait: Hashable, Sendable {
    /// The conversation's first page is in.
    case page
    /// Meet Chief is placed, or known not to show.
    case chief
}
