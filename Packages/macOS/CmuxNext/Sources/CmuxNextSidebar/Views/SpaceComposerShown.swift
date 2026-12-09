/// What the Create a Space page shows of its space, compared for a change: the App reads it again on each change of
/// the space, its window or the browser profiles, and the page follows it.
public struct SpaceComposerShown: Equatable, Sendable {
    /// The space still exists.
    public var exists: Bool
    /// The space the page's window shows now (a swipe moves it to another).
    public var shownSpace: String?
    public var workspace: String?
    public var icon: String?
    public var theme: String?
    public var browserProfile: String?
    /// The space's own window background (nil: Same as App).
    public var background: String?
    public var profileIDs: [String]

    public init(exists: Bool, shownSpace: String?, workspace: String?, icon: String?, theme: String?, browserProfile: String?,
                background: String?, profileIDs: [String]) {
        (self.exists, self.shownSpace, self.workspace, self.icon) = (exists, shownSpace, workspace, icon)
        (self.theme, self.browserProfile, self.background, self.profileIDs) = (theme, browserProfile, background, profileIDs)
    }
}
