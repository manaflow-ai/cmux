import Foundation

extension DevSwitch {
    /// What a tab's page menu lists while the tab's drawer is one tap away in the top bar (the
    /// paged strip): on a web page, the ≡ in its bottom row. "full" is today's menu, the same rows as
    /// the drawer (Aziz, 2026-12-06: "since we have a top drawer menu this native menu has most of
    /// its actions duplicated"); the others are the prototypes (CmuxMobileWorkspaces
    /// `PageMenuVariant`). The drawer, a card's long-press menu and the command palette keep every
    /// row in all of them. Release builds always use "full".
    public static let tabsPageMenu = DevSwitch("tabs.pageMenu", title: "Page Menu", default: "full", [
        "full": "Same rows as the tab drawer",
        "page": "A: the page's own tools",
        "submenu": "B: page tools + More submenu",
        "palette": "C: four tools + All Actions…",
        "drawer": "D: opens the tab drawer",
    ])
}
