/// Whether the keyboard goes when another tab becomes the page.
///
/// Safari takes the keyboard down when you switch tabs, and the zoom to the grid already does
/// (cmux#74696). A live page beside the active one stays mounted, so without this a keyboard its
/// own view held (the Mac's streamed browser with its key bar, a web page's field) stayed up under
/// the next tab, and its typing went to the page left behind (Aziz, 2026-12-04).
enum TabSwitchKeyboard {
    /// The tab that was the page lets the keyboard go: another tab replaced it on the settled page
    /// (not on the grid, where the zoom took it already), unless the address field is open or the
    /// new tab takes the keyboard itself (its address field opening, or a tab the New Tab menu
    /// made, whose field can rise as it reaches the window).
    static func leavingPageLetsGo(hadActive: Bool, onPage: Bool, editingAddress: Bool,
                                  opensAddress: Bool, madeByNewTab: Bool) -> Bool {
        hadActive && onPage && !editingAddress && !opensAddress && !madeByNewTab
    }
}
