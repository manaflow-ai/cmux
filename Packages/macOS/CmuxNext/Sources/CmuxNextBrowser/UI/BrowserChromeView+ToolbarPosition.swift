public import AppKit
public import CmuxNextDesign

// `browser.toolbarPosition`: the toolbar rows (toolbar, accessory bar, the
// pane's tab strip band) above the page, or mirrored below it. The find pill
// and the permission bar sit at the page's edge by the toolbar, and the
// omnibar's suggestions and the toolbar's menus open toward the page
// (`NSView.toolbarOpensUpward`).
extension BrowserChromeView: ToolbarEdgeHosting {
    public var showsToolbarRow: Bool { !isToolbarHidden }
    /// The toolbar row's height now (0 while it is hidden): a host that shows only the row sizes it to this.
    public var toolbarRowHeight: CGFloat { isToolbarHidden ? 0 : currentToolbarHeight }

    func applyToolbarPosition() {
        toolbarEdge.activate(toolbarPosition)
        needsLayout = true
    }
}
