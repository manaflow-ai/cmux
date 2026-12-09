public import AppKit

/// Meet Chief (``HomeChiefOnboardingCard``) on the empty Chief chat: the host shows the state of the app's
/// ``ChiefOnboarding`` here and runs the clicks it reports (``onChiefOnboarding``). While it shows it takes the
/// first-run panel's place, between the header (and anything pinned under it) and the message box, and the chat's
/// own messages hide until it ends.
extension HomeNativeTranscriptView {
    /// Shows Meet Chief at `state`, or removes it (nil). The card rises in the first time it shows; a new step
    /// changes its content in place.
    /// - Parameter state: What the card shows, nil for no card.
    public func showChiefOnboarding(_ state: HomeChiefOnboardingState?) {
        let appearing = chiefOnboarding.state == nil && state != nil
        if let state {
            chiefOnboarding.apply(state)
        } else if chiefOnboarding.state != nil {
            chiefOnboarding.clear()
        }
        chiefOnboarding.isHidden = state == nil
        // Meet Chief shows only its own messages: the chat's rows (the welcome, an earlier conversation) hide while
        // it shows and come back as they were when it ends (Lucas 2026-12-08).
        transcript.rowsHidden = state != nil
        updateFirstRun()
        needsLayout = true
        if appearing { chiefOnboarding.animateIn() }
    }

    /// A click on the card: the host runs it; a prompt also puts the keyboard back in the message box.
    func chiefOnboardingClicked(_ action: HomeChiefOnboardingAction) {
        onChiefOnboarding(action)
        if case .starter = action { transcript.focusPrimaryInputForTyping() }
    }

    /// A message sent from the box while the card shows: the host holds it until the startup check ends (true: the
    /// box clears and the card shows it as sent); false sends it as usual.
    func chiefOnboardingAnswered(_ text: String) -> Bool {
        guard !sendingChiefOnboardingHeld, !chiefOnboarding.isHidden, chiefOnboarding.state != nil else { return false }
        return onChiefOnboardingSend(text)
    }

    /// Shows `text` on the card as the person's message waiting for the check (nil: none).
    public func showChiefOnboardingHeld(_ text: String?) {
        chiefOnboarding.showHeld(text)
        needsLayout = true
    }

    /// Whether a message waits on the card for the startup check.
    public var isChiefOnboardingHolding: Bool { !chiefOnboarding.held.isHidden }

    /// Sends `texts` to Chief through the message box, in order, as if typed: the held messages once the check ended,
    /// or a prompt. A box the person already typed in or attached to is never replaced and its files never ride
    /// along: the messages go back into the box ahead of the person's words, to send when they choose.
    public func sendChiefOnboardingMessages(_ texts: [String]) {
        guard !texts.isEmpty else { return }
        guard transcript.draftText.isEmpty, transcript.draftAttachments.isEmpty else {
            transcript.setDraft((texts + [transcript.draftText]).filter { !$0.isEmpty }.joined(separator: "\n\n"))
            return
        }
        sendingChiefOnboardingHeld = true
        defer { sendingChiefOnboardingHeld = false }
        for (index, text) in texts.enumerated() {
            transcript.setDraft(text)
            // Refused (the owner cannot take it): this one and the rest stay in the box, nothing lost.
            if transcript.sendDraft() != nil {
                transcript.setDraft(texts[index...].joined(separator: "\n\n"))
                return
            }
        }
    }

    /// Chief's opening lines for `engine` (the greeting, what it does, and what it runs on), to keep as Chief's
    /// messages when the conversation starts. Read from the engine, not the card's views, which follow it a turn
    /// later. On Particle-1 (nothing signed in) its terms stay with them, as the card's option shows them: free,
    /// non-ZDR, shared for training.
    public func chiefOnboardingLines(_ engine: HomeChiefOnboardingEngine?) -> [String] {
        let lines = [HomeChiefOnboardingStrings.greeting, HomeChiefOnboardingStrings.capabilities,
                     HomeChiefOnboardingCard.detectedLine(engine?.detected)]
        guard engine?.detected?.noneSignedIn == true else { return lines }
        return lines + ["\(HomeChiefOnboardingStrings.particle) · \(HomeChiefOnboardingStrings.particleSubtitle)"]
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
