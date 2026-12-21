public import AppKit

/// Showing and hiding the find pill (Cmd-F, the "find" action with its text); the pill runs its own fade.
extension BrowserChromeView {
    public func showFindBar(text: String? = nil, takeFocus: Bool = true) {
        guard !returningFromFind else { return }
        let findBar = self.findBar, reopening = findBar.present()
        if reopening { updateOcclusion() }
        findBar.open(text: text, takeFocus: takeFocus, reopening: reopening)
    }

    public func hideFindBar() {
        guard let findBar = pageBars.findBarIfMade, !findBar.isHidden, !findBar.isFadingOut else { return }
        // Resigning the editor can reapply the old keyboard target: focus the page first so Find does not restart.
        returningFromFind = true; defer { returningFromFind = false }
        returnFocusToPage()
        findBar.dismiss { [weak self] in self?.updateOcclusion() }
    }
}
