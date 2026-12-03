import AppKit
import CmuxNextDesign

// A one-line notice over the bottom of the page (BrowserNoticeView). The
// host decides when to show one; the chrome keeps at most one and removes it
// when the user closes it or its time ends (BrowserNoticeView.shownDuration).
extension BrowserChromeView {
    /// Shows `text` in a dismissible pill at the bottom of the page,
    /// replacing any notice already shown. It floats on the window's overlay
    /// host (`PageFloatingOverlays`), so it shows above Chromium pages too.
    public func showNotice(_ text: String) {
        showNotice(text, action: nil)
    }

    /// Shows `text` with one action button (`title`, `run`), or none.
    public func showNotice(_ text: String, action: (title: String, run: () -> Void)?) {
        let notice = currentNotice ?? makeNotice()
        notice.text = text
        notice.action = action
        // Shown again, or replaced: its time starts over.
        notice.restartTimer()
        syncPageOverlays()
    }

    /// The person closes the notice: it goes from the tab it shows for too, so no chrome shows it again
    /// (`BrowserChromeTabState.notice`).
    public func closeNotice() {
        if let text = currentNotice?.text, boundState?.notice?.text == text { boundState?.notice = nil }
        hideNotice()
    }

    /// Removes the notice, if any; the tab it shows for keeps it (``closeNotice()`` is the person's close).
    public func hideNotice() {
        guard let notice = currentNotice else { return }
        notice.isDismissing = true
        notice.stopTimer()
        pageOverlays.release(notice)
        Motion.overlays.animate(.fadeOut, in: notice, { notice.animator().alphaValue = 0 }, completion: { [weak self] in
            self?.pageOverlays.remove(notice)
        })
    }

    /// The notice text on screen (tests, diagnostics).
    public var noticeText: String? { currentNotice?.text }

    /// The notice's view tree with each frame and any label text (diagnostics).
    public var noticeLayout: [String]? { currentNotice?.layoutReport }

    /// Where the notice draws (diagnostics): `overlay_host` (above pages),
    /// `window` (under a Chromium page), `offscreen` (parked), nil: none.
    public var noticePlacement: String? {
        currentNotice.map { $0.window is OverlayHostPanel ? "overlay_host" : $0.window == nil ? "offscreen" : "window" }
    }

    /// Whether a click at the notice's center goes to the overlay host
    /// (diagnostics); nil when no notice is presented.
    public var noticeTakesMouse: Bool? { (pageOverlays.views.last { $0 is BrowserNoticeView }).flatMap(pageOverlays.takesMouse) }

    var currentNotice: BrowserNoticeView? {
        pageOverlays.views.lazy.compactMap { $0 as? BrowserNoticeView }.first { !$0.isDismissing }
    }

    private func makeNotice() -> BrowserNoticeView {
        let notice = BrowserNoticeView(clock: pageOverlays.clock)
        notice.onClose = { [weak self] in self?.closeNotice() }
        // Its time ended, unless another notice took its place since: one its tab keeps until its condition ends
        // (`BrowserChromeTabState.showNotice(_:action:untilResolved:)`) only fades, so a pane that shows the tab again
        // says it again; any other goes as the close button does, from its tab too.
        notice.onTimeout = { [weak self, weak notice] in
            guard let self, let notice, currentNotice === notice else { return }
            if let kept = boundState?.notice, kept.untilResolved, kept.text == notice.text { hideNotice() } else { closeNotice() }
        }
        pageOverlays.add(notice)
        notice.alphaValue = 0
        syncPageOverlays()
        Motion.overlays.animate(.fadeIn, in: notice) { notice.animator().alphaValue = 1 }
        return notice
    }

    /// Places the floating page cards over the page area (or takes them
    /// off screen while this chrome is out of a window or hidden).
    func syncPageOverlays() {
        // The cookie import card shows only while the tab shown has the keyboard; a chrome with no bound tab
        // state (a single page) keeps it shown.
        if let card = currentCookieImportCard {
            let waits = boundState.map { !$0.hasKeyboard } ?? false
            // Seen and then left: it goes, never to come back on refocus (``BrowserCookieImportCard/wasSeen``).
            if waits, card.wasSeen {
                hideCookieImportOffer()
            } else {
                card.waitsForFocus = waits
                if !waits, card.isMeasured, !card.isHidden { card.wasSeen = true }
            }
        }
        pageOverlays.sync()
    }
}
