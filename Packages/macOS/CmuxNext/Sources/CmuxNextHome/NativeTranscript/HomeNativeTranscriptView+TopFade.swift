import AppKit
import CmuxNextCompat
import CmuxNextHomeModel
import MessagesLabHome

extension HomeNativeTranscriptView {
    /// Chief frame Focus: the transcript's reading column (about 70 characters of body text).
    static let focusReadingWidth: CGFloat = 680

    /// Debug Settings > Home > Top of the chat, live: every open chat with a header takes a new
    /// choice at once (MessagesLabHome `HomeTopFadeStyle`; Lawrence 2026-10-23).
    func followTopFadeStyle() {
        follows["topFade"] = CancellableTracking.track {
            _ = HomeTunables.chiefSurface()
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
        let look = HomeTunables.chiefSurface().look
        let style = look.headerBand ?? HomeTunables.topFadeStyle.value.style
        // Debug Settings > Home > Chief frame: a frame that draws the Chief's name itself hides the
        // chat's avatar and name pill, live; Focus also holds the transcript to a reading column.
        let frame = HomeTunables.frame.value
        if !showsHeader {
            transcript.setBareTop()
        } else if frame.showsChatHeader {
            transcript.setHeaderHidden(false)
            transcript.setTopFadeStyle(style)
        } else {
            transcript.setHeaderHidden(true)
        }
        frameReadingWidth = frame == .focus ? Self.focusReadingWidth : nil
        transcript.setSurfaceLook(look)
    }
}
