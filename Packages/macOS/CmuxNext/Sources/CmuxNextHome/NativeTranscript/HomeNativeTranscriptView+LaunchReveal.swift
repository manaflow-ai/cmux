/// A launch's hold on Home (RFD 0082): the still drops when Home is drawn, Meet Chief included.
extension HomeNativeTranscriptView {
    /// A launch holds a Home still being made (WorkspaceContentController) until its first page is in
    /// (``launchArrived(_:)`` `.page`, from the host) and Meet Chief settled (`.chief`, from ``ChiefOnboarding``'s
    /// follow: the card placed, or known not to show, once the launch decided; that comes at the end of restore,
    /// after the first page). Then `ready` runs once, the host's ``LaunchReveal`` mark, bounded by its cap.
    /// - Parameters:
    ///   - held: Whether a launch still holds this Home; false (a Home made after launch): `ready` runs at the page.
    ///   - ready: Marks this Home ready.
    public func holdLaunchReveal(_ held: Bool, ready: @escaping () -> Void) {
        holdsLaunchReveal = held
        launchWaits = held ? [.page, .chief] : [.page]
        launchReady = ready
    }

    /// One of ``holdLaunchReveal(_:ready:)``'s waits came; the last one shows this Home.
    public func launchArrived(_ wait: HomeLaunchWait) {
        guard launchWaits.remove(wait) != nil, launchWaits.isEmpty else { return }
        holdsLaunchReveal = false
        launchReady()
        launchReady = {}
    }
}

/// What a launch's Home waits for before it shows (``HomeNativeTranscriptView/holdLaunchReveal(_:ready:)``).
public enum HomeLaunchWait: Hashable, Sendable {
    /// The conversation's first page is in.
    case page
    /// Meet Chief is placed, or known not to show.
    case chief
}
