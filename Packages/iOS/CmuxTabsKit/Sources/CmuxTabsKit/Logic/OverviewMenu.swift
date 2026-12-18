/// The grid's More menu (the top-right ellipsis): the kit's own rows about every tab, then the
/// host's sections (`TabsDataSource.overviewMenu()`).
enum OverviewMenu {
    static let closeAllTitle = "Close All Tabs"
    static let closeAllSymbol = "xmark"

    /// The host's sections as the menu shows them: a section with no row is left out (it would
    /// draw a divider, or a header, with nothing under it), here and in every submenu.
    static func sections(_ sections: [TabsKitMenuSection]) -> [TabsKitMenuSection] {
        sections.compactMap { section -> TabsKitMenuSection? in
            guard !section.items.isEmpty else { return nil }
            return TabsKitMenuSection(title: section.title, section.items.map(pruned))
        }
    }

    /// A submenu's groups (no headers), pruned the same way.
    static func groups(_ groups: [[TabsKitMenuItem]]) -> [[TabsKitMenuItem]] {
        groups.filter { !$0.isEmpty }.map { $0.map(pruned) }
    }

    private static func pruned(_ item: TabsKitMenuItem) -> TabsKitMenuItem {
        var item = item
        item.children = groups(item.children)
        return item
    }
}
