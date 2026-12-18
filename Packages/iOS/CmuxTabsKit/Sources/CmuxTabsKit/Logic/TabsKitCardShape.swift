/// What of its page a grid card shows (developer switch `devswitch.tabs.cardShape`). A page is
/// taller than Safari's card (2.17 against 1.41 on an iPhone), so a third of it has to leave the
/// card on the way: with `safari` that is content, and it moves against the card's edges as the
/// page zooms (a terminal's rows slide up to its newest ones; a chat's composer and newest turn
/// are cut). The others give the card the shape of what it shows, so the zoom is one scale.
public enum TabsKitCardShape: String, Sendable, Equatable, CaseIterable {
    /// Safari's iPhone card: the top of the page across its width (the page's band, whole, in a
    /// regular width and height).
    case safari
    /// What is between the page's bars: below the top bar's inset, above the bottom bar's and
    /// what rests on it (`TabsDataSource.cardBottomChrome`). The bars hold none of the tab's
    /// content and fade with the zoom, so nothing the card shows moves against its edges.
    case viewport
    /// The whole screen, bars' bands included, two cards across.
    case page
    /// The whole screen, three cards across.
    case pageThree

    /// Cards across a compact width.
    var compactColumns: Int { self == .pageThree ? 3 : 2 }
}
