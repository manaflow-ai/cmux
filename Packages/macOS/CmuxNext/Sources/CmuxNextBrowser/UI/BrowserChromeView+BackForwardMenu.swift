import AppKit

/// Back/forward menus (right-click or long-press Back or Forward): built by the chrome's navigation buttons
/// (`BrowserNavigationButtons+Menus`, Chrome 156's `BackForwardMenuModel`).
extension BrowserChromeView {
    func backForwardMenu(forward: Bool) -> NSMenu? { navigationButtons.backForwardMenu(forward: forward) }
}

extension BrowserNavigationEntry {
    /// The entry's name in the Back and Forward menus and the palette's list: its title, else its address.
    public var menuTitle: String {
        title.flatMap { $0.isEmpty ? nil : $0 } ?? url?.absoluteString ?? ""
    }
}
