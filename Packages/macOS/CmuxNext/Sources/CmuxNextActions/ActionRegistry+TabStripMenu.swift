public import AppKit

extension ActionRegistry {
    /// The tab bar's empty-area menu (`ActionMenuContext.tabStrip`; the strip's or the vertical list's;
    /// Edge's and Chrome's vertical-tab menus): New Tab, Reopen Closed Tab, Bookmark All Tabs, Move All
    /// Tabs to a New Workspace; the vertical tabs rows; Task Manager.
    public func makeTabStripMenu(target: ActionTargetRef, machineID: String? = nil) -> NSMenu {
        makeContextMenu(for: .tabStrip, target: target, machineID: machineID)
    }
}
