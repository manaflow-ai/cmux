import Foundation

extension DevSwitch {
    /// Where a sideways swipe between a workspace's tabs starts (TabsKit `ContentPaging.Surface`):
    /// anywhere on the tab, or only on its bottom bar (a chat's composer, a terminal's key row and
    /// composer, a web page's address row), as Safari's address bar swipes between tabs.
    public static let tabsPagingSurface = DevSwitch("tabs.pagingSurface", title: "Swipe Between Tabs From", default: "page", [
        "page": "Anywhere on the Tab", "bar": "Bottom Bar Only",
    ])
}
