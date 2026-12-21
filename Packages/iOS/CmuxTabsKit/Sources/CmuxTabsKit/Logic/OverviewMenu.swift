/// The grid's More menu (the top-right ellipsis): the host's sections when it has any
/// (`TabsDataSource.overviewMenu()`: a workspace's Select Tabs, its own actions and Close All Tabs,
/// the kit's steps asked through `TabsKitOverviewRequest`), else the kit's own row about every tab,
/// Close All Tabs. New tabs are the bottom bar's (+), on the same screen, never a row here.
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

    /// Whether More shows the kit's own row: only while the host shows nothing (`sections`, pruned).
    /// A host with rows makes the whole menu, Close All Tabs included, so no row shows twice.
    static func showsKitRows(_ sections: [TabsKitMenuSection]) -> Bool { sections.isEmpty }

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
