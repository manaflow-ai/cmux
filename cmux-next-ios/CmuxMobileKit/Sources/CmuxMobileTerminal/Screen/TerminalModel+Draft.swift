#if os(iOS)
import Foundation

/// The composer's draft across a rebuilt terminal (Leo, 2026-11-21: "the connection f***ing
/// lagged ... and my drafted message on ios in the f***ing round composer got lost").
extension TerminalModel {
    /// What the tab's draft is on disk: the composer's text, or else a send made while the Mac
    /// was unreachable that has not reached it yet (it comes back if it never does).
    public var draftToKeep: String {
        composerText.isEmpty ? (heldComposerSend?.text ?? "") : composerText
    }

    /// A send held for the Mac went to it another way (a new tab's typed keys handed to the
    /// Mac's terminal): it never comes back to the composer as not sent.
    public func forgetHeldSend() { heldComposerSend = nil }

    /// Keys typed into a new tab before its Mac made it: sent once this terminal is attached.
    public func sendOnceAttached(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        if connectionState.isAttached { session.send(bytes) } else { inputForAttach.append(bytes) }
    }

    /// This terminal replaces `previous` (the placeholder became the live session, or a
    /// reconnect rebuilt it): the draft and attachments come along. A send `previous` still
    /// held for an unreachable Mac never went (its session stops with it), so it comes back
    /// to the composer, said not sent, rather than vanish.
    public func adoptComposer(from previous: TerminalModel) {
        if composerText.isEmpty {
            if !previous.composerText.isEmpty {
                composerText = previous.composerText
            } else if let held = previous.heldComposerSend {
                composerText = held.text
                composerNotice = TerminalConnectionState.inputNotSentNotice
            }
        }
        if attachments.isEmpty { attachments = previous.attachments }
        // The page shown keeps its focus: a placeholder replaced by its live session (a new tab
        // the Mac took over) had the composer focused, and the new composer takes it as it reaches
        // the window, in the same update the old one leaves, so the keyboard stays up instead of
        // dropping and rising again (I24, Aziz 2026-12-03: "the transition feels hard to follow").
        // A focus the placeholder still waited for (its page mid-slide) is this composer's now:
        // the placeholder's page, kept over this one until it draws, must not take it too.
        if previous.composerFocused || previous.composerFocusOnAppear {
            previous.composerFocusOnAppear = false
            focusComposer()
        }
        // Its rows are laid out over the keyboard that is up now, not a keyboard's height lower
        // until the new controller first reads the keyboard.
        keyboardVisible = previous.keyboardVisible
    }

    /// A cold start (or a host built with nothing before it): the tab's draft from disk.
    public func restoreDraft(_ text: String?) {
        guard composerText.isEmpty, let text, !text.isEmpty else { return }
        composerText = text
    }
}
#endif
