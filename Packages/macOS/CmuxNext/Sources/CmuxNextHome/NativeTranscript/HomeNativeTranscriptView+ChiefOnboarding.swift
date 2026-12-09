public import AppKit

/// Meet Chief (``HomeChiefOnboardingCard``) on the empty Chief chat: the host shows the state of the app's
/// ``ChiefOnboarding`` here and runs the clicks it reports (``onChiefOnboarding``). While it shows it takes the
/// first-run panel's place, between the header (and anything pinned under it) and the message box. The message box
/// stays live: the first message the person sends ends it, with Chief's greeting kept above that message.
extension HomeNativeTranscriptView {
    /// Shows Meet Chief at `state`, or removes it (nil). It rises in the first time it shows; a new state changes
    /// its content in place.
    /// - Parameter state: What Meet Chief shows, nil for none.
    public func showChiefOnboarding(_ state: HomeChiefOnboardingState?) {
        let appearing = chiefOnboarding.state == nil && state != nil
        if let state {
            chiefOnboarding.apply(state)
        } else if chiefOnboarding.state != nil {
            chiefOnboarding.clear()
        }
        chiefOnboarding.isHidden = state == nil
        // Meet Chief shows only its own messages: the chat's rows (an earlier conversation, when it was reopened
        // from the palette) hide while it shows and come back as they were when it ends (Lucas 2026-12-08).
        transcript.rowsHidden = state != nil
        updateFirstRun()
        needsLayout = true
        if appearing { chiefOnboarding.animateIn() }
    }

    /// A click on Meet Chief: the host runs it.
    func chiefOnboardingClicked(_ action: HomeChiefOnboardingAction) {
        onChiefOnboarding(action)
    }

    /// A message sent from the box while Meet Chief shows: Meet Chief takes it (true, and the box clears), keeps
    /// Chief's greeting in the chat, and sends it on (``sendChiefOnboardingHeld(_:)``). False sends it as usual: no
    /// Meet Chief on screen, or the message is the one it sends on.
    func chiefOnboardingAnswered(_ text: String) -> Bool {
        guard !sendsChiefOnboardingHeld, !chiefOnboarding.isHidden, chiefOnboarding.state != nil else { return false }
        onChiefOnboarding(.send(text))
        return true
    }

    /// Sends `text` to the Chief as the person's own message: the one Meet Chief took from the box, or a prompt
    /// clicked under Chief's messages. What the person typed in the box meanwhile stays there.
    /// - Parameter text: The message.
    public func sendChiefOnboardingHeld(_ text: String) {
        let typed = transcript.draftText
        sendsChiefOnboardingHeld = true
        transcript.setDraft(text)
        let refused = transcript.sendDraft()
        sendsChiefOnboardingHeld = false
        // Refused (the transcript is not ready): the text stays in the box for the person to send.
        if refused == nil { transcript.setDraft(typed) }
        transcript.focusPrimaryInputForTyping()
    }

    /// Places Meet Chief as the chat's first messages (the lab's inline variant): the column runs from the
    /// transcript's leading edge to its trailing edge, 20 points in (each side's tail reaches past it), Chief's
    /// side no wider than its own column; it starts 16 points under the top of `panel` (the first-run panel's
    /// frame). A conversation taller than the pane keeps its newest step above the message box, as a chat scrolled
    /// to the end does: the answered steps go up under the header.
    func layoutChiefOnboarding(in panel: CGRect) {
        guard !chiefOnboarding.isHidden else { return }
        let scale = chiefOnboarding.scale, tail = HomeChiefOnboardingBubble.tailReach * scale
        let edge = 20 * scale
        let width = max(0, panel.width - 2 * edge + 2 * tail).rounded()
        let height = chiefOnboarding.height(for: width)
        // Taller than the room: it ends 12 pt above the composer, not on it (Lucas 2026-12-08).
        let top = panel.minY + 16 * scale, bottom = panel.maxY - 12 * scale
        let y = height > bottom - top ? bottom - height : top
        let frame = CGRect(x: (panel.minX + edge - tail).rounded(), y: y.rounded(), width: width, height: height)
        if chiefOnboarding.frame != frame { chiefOnboarding.frame = frame }
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// Meet Chief is on screen (capture scenes settle on it).
    public var debugChiefOnboardingShown: Bool {
        !chiefOnboarding.isHiddenOrHasHiddenAncestor && chiefOnboarding.window != nil && chiefOnboarding.frame.height > 0
    }
    /// The state Meet Chief shows, nil for none.
    public var debugChiefOnboardingState: HomeChiefOnboardingState? { chiefOnboarding.state }
    #endif
}
