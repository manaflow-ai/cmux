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
    ///
    /// `sameViews`: the tab that is active now is the one that left under another id
    /// (``takesOverViews(old:oldViewID:new:newViewID:)``). Nothing on screen changed, so its keyboard stays where it is.
    static func leavingPageLetsGo(hadActive: Bool, onPage: Bool, editingAddress: Bool,
                                  opensAddress: Bool, madeByNewTab: Bool, sameViews: Bool = false) -> Bool {
        hadActive && onPage && !editingAddress && !opensAddress && !madeByNewTab && !sameViews
    }

    /// Whether the tab active now is the tab that was active, under another id: it has that
    /// tab's views (`TabsKitTab.viewID`). A backend gives a tab a new id without the person
    /// doing anything: the Mac's tab taking over one opened here, and a terminal whose Mac
    /// daemon restarted and numbered its surfaces again (pair runs, 2026-12-14: the page stayed
    /// and the keyboard was taken from it as for a tab switch; 35 of 50 keys typed on a hardware
    /// keyboard then reached nothing). `oldViewID`: the view identity the tab that left was last
    /// seen with (nil: never seen, its id is its identity).
    static func takesOverViews(old: String?, oldViewID: String?, new: String?, newViewID: String?) -> Bool {
        guard let old, let new, old != new, let newViewID else { return false }
        _ = (newViewID, oldViewID)
        return false // red: not told apart from a tab switch yet
    }
}
