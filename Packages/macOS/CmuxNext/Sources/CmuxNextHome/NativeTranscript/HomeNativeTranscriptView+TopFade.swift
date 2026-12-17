import AppKit
import CmuxNextCompat
import CmuxNextHomeModel
import MessagesLabHome

extension HomeNativeTranscriptView {
    /// Debug Settings > Home > Top of the chat, live: every open chat with a header takes a new
    /// choice at once (MessagesLabHome `HomeTopFadeStyle`; Lawrence 2026-10-23).
    func followTopFadeStyle() {
        follows["topFade"] = CancellableTracking.track {
            _ = HomeTunables.surfaceStyle.value
            applyTopFadeStyle()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.followTopFadeStyle() }
        }.registration.held
    }

    /// The chosen top fade, or no header's own fade (``HomeTunables/chatHeader`` off). Also from
    /// `applyTheme`, so the bands take a new theme's background.
    func applyTopFadeStyle() {
        // Debug Settings > Home > Chief surfaces: a look without glass draws its own top (an opaque band,
        // a hairline, a fade or a shadow) in place of the chosen one, and its own pill and message box.
        let look = HomeTunables.surfaceStyle.value.look
        let style = look.headerBand ?? HomeTunables.topFadeStyle.value.style
        if showsHeader { transcript.setTopFadeStyle(style) } else { transcript.setBareTop() }
        transcript.setSurfaceLook(look)
    }
}
