import AppKit
import CmuxNextPages
import os

private let loadingLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-pane.webview")

extension AgentPaneView {
    /// The loading state's give-up (``AgentPaneLoadingView/giveUpWhenSeenUnpainted(_:)``): a page that drew a
    /// frame but never reported it shows as it is. One whose document drew nothing at all yet (``PageWebView/hasPainted``,
    /// the native first-frame probe) keeps the loading state, or the picture under it, and is checked again: showing
    /// it showed an empty document over the wallpaper for as long as the load took (12 to 70 s under load, Leo
    /// 2026-11-22: "compLETELY blanked out this agent chat").
    func armPaintGiveUp() {
        loadingView.giveUpWhenSeenUnpainted { [weak self] in
            guard let self, !model.hasPainted else { return }
            let kept = Self.giveUpKeepsCover(documentDrew: page.map(\.hasPainted), pageAnswered: model.hasHandshake)
            if page != nil { documentCover.gaveUp(kept: kept) }
            // A picture of a working page never stays over a page that gave up: the loading state shows, or the page as it is.
            dropPictureBelow(showsLoading: kept)
            if kept {
                loadingLogger.error("agent pane page did not report its first paint in sight and its document drew nothing; keeps its loading state session=\(self.model.sessionId ?? "none", privacy: .public)")
                // Checked again once the document draws or the page answers, not on a timer until then.
                guard let page else { armPaintGiveUp(); return }
                loadingView.rearmWhenDocumentPaints(page, answered: { [weak self] fire in self?.model.whenHandshaked { fire() } }) { [weak self] in self?.armPaintGiveUp() }
                return
            }
            loadingLogger.error("agent pane page did not report its first paint in sight; showing it")
            model.markPainted()
        }
    }

    /// Whether the give-up keeps the cover: the page host knows its document drew no frame yet. The old host
    /// (nil) has no such probe and shows the page, as before. A page that answered its handshake is running and
    /// drawing (its composer, or the failure it says): its first-frame probe was lost (a `cmuxPagePainted` whose
    /// sender check failed under load), not its document, and keeping the cover held a blank pane over a live
    /// new chat until its machine answered, minutes on a slow Cloud link (2026-11-29: 192 s, 444 s).
    static func giveUpKeepsCover(documentDrew: Bool?, pageAnswered: Bool = false) -> Bool {
        documentDrew == false && !pageAnswered
    }
}
