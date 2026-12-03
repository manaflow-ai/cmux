import Foundation

/// Tabs that belong together, such as the tabs of one Mac pane. In the grid a
/// stack of two or more tabs shows as one card (its front tab) in a liquid
/// glass encasement with a chevron; tapping the chevron morphs the
/// encasement open and shows every tab of the stack in place, and tapping it
/// again folds them back under the front card.
///
/// Return one from `TabsDataSource.stack(of:)` for each tab that is in a
/// stack (the same `id` for all its tabs). A tab alone in its stack, or a
/// pinned tab, shows as a plain card.
public struct TabsKitStack: Hashable, Sendable {
    /// Identifies the stack: the same for every tab in it (a pane's id).
    public var id: String
    /// What the stack is called, for VoiceOver ("Pane 2").
    public var title: String
    /// The tab a folded stack shows when the active tab is not in it (the
    /// tab the pane shows on the Mac). Nil: the stack's first tab.
    public var frontTabID: TabsKitTab.ID?

    public init(id: String, title: String, frontTabID: TabsKitTab.ID? = nil) {
        self.id = id
        self.title = title
        self.frontTabID = frontTabID
    }
}

/// Where a stack's open and fold control sits on its front card in the grid
/// (`tabsKitStackControl`). Every variant keeps the card's close button in
/// its corner, and tapping the glass encasement also opens and folds. The
/// raw values are the letters the four were proposed under (PR #53539).
public enum TabsKitStackControl: String, CaseIterable, Sendable {
    /// A: a chevron button in the corner, the close button to its left.
    case cornerChevron = "a"
    /// B: a "3 ⌄" capsule after the title, in the title row under the card.
    case titleCapsule = "b"
    /// C: a folder tab on the encasement above the card ("docs · 3 ⌄");
    /// rows sit `folderTabHeadroom` further apart to make room for it.
    case folderTab = "c"
    /// D: a "▢ 3 ⌄" badge at the card's top leading corner, across from the close button.
    case countBadge = "d"
}
