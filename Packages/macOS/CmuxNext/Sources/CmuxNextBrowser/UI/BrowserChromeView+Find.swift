public import AppKit
import CmuxNextDesign

/// Showing and hiding the find pill (Cmd-F, the "find" action with its text).
extension BrowserChromeView {
    public func showFindBar(text: String? = nil, takeFocus: Bool = true) {
        guard !returningFromFind else { return }
        let findBar = self.findBar, reopening = shownFindBar == nil
        let needsFade = reopening || findBar.alphaValue < 1
        findBarGeneration += 1; findBarPresented = true; findBarFadingOut = false
        if findBar.isHidden { findBar.isHidden = false; findBar.alphaValue = 0 }
        if needsFade { Motion.overlays.animate(.fadeIn, in: findBar) { findBar.animator().alphaValue = 1 } }
        if reopening { updateOcclusion() }
        findBar.open(text: text, takeFocus: takeFocus, reopening: reopening)
    }

    public func hideFindBar() {
        guard let findBar = pageBars.findBarIfMade, !findBar.isHidden, !findBarFadingOut else { return }
        // Resigning the editor can synchronously reapply the old keyboard target. Give the page
        // focus before hiding the bar so dismissal cannot restart Find at the first match.
        returningFromFind = true
        defer { returningFromFind = false }
        returnFocusToPage()
        findBarPresented = false; findBarFadingOut = true; findBarGeneration += 1; let gen = findBarGeneration
        Motion.overlays.animate(.fadeOut, in: findBar, { findBar.animator().alphaValue = 0 }, completion: { [weak self] in
            guard let self, self.findBarGeneration == gen, !self.findBarPresented else { return }
            self.findBarFadingOut = false; self.pageBars.findBarIfMade?.isHidden = true; self.updateOcclusion()
        })
    }
}
