import AppKit
import CmuxNextDesign

// The toolbar row hides while the page is in pane fullscreen, while the
// person hid it (Toggle Omnibar), or for a tab that is a plain pane (`BrowserTab.hidesToolbar`).
extension BrowserChromeView {
    /// Toggle Omnibar (`palette.browserToggleOmnibar`): hides the address bar
    /// row of this tab, or shows it again. Pane fullscreen still hides it.
    public func toggleOmnibar() {
        isOmnibarHidden.toggle()
        setToolbarHidden(wantsToolbarHidden)
    }

    /// Whether the toolbar row should be hidden now.
    var wantsToolbarHidden: Bool { isOmnibarHidden || tab.state.isContentFullscreen || tab.hidesToolbar }

    func setToolbarHidden(_ hidden: Bool) {
        guard hidden != isToolbarHidden else { return }
        isToolbarHidden = hidden
        // The pane's tab row divider follows the row (`ToolbarEdgeHosting.showsToolbarRow`): its pane lays out again.
        var pane = superview
        while let view = pane, !(view is PaneContentChrome) { pane = view.superview }
        pane?.needsLayout = true
        let height = hidden ? 0 : currentToolbarHeight
        if !hidden { toolbar.isHidden = false; separator.isHidden = false }
        accessoryBar.isHidden = hidden
        applyAccessoryHeight()
        toolbarAnimationGeneration += 1; let gen = toolbarAnimationGeneration
        Motion.overlays.animateTimed(hidden ? .disappear : .appear, in: self, {
            // Outside a window no display runs the animation, so set the constant directly.
            (self.window == nil ? self.toolbarHeight : Motion.animator(self.toolbarHeight, in: self)).constant = height
            self.layoutSubtreeIfNeeded()
        }, completion: { [weak self] in
            guard let self, self.toolbarAnimationGeneration == gen, self.isToolbarHidden else { return }
            self.toolbar.isHidden = true; self.separator.isHidden = true
        })
    }
}
